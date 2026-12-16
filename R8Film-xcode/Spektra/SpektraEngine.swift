/*
    R8Film — Swift front end of the spektrafilm engine (GPLv3).

    Film modeling powered by spektrafilm (https://github.com/andreavolpato/spektrafilm),
    GPLv3, (c) Andrea Volpato. Film and paper profiles and the spectral table are
    "spektrafilm by Andrea Volpato", licensed CC BY-SA 4.0 (SPEKTRAFILM_LICENSE.txt).
    Engine ported from darktable's spektrafilm module (src/iop/spektrafilm.c).
*/
import CoreImage
import Foundation
import Metal
import os

/// A film stock from the spektrafilm data pack.
nonisolated struct SpektraStock: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case negative, slide, blackAndWhite }

    /// Profile file stem, e.g. "kodak_portra_400".
    let id: String
    let name: String
    let kind: Kind
    /// Paper (printing profile) the negative is printed on; nil for slides, which are scanned directly.
    let paper: String?

    var summary: String {
        switch kind {
        case .negative: "Colour negative, printed on \(SpektraEngine.shared.displayName(of: paper))"
        case .slide: "Colour slide film, scanned"
        case .blackAndWhite: paper == nil ? "Black & white reversal, scanned"
                                          : "Black & white negative, printed on \(SpektraEngine.shared.displayName(of: paper))"
        }
    }
}

/// The adjustable part of a spektrafilm render.
nonisolated struct SpektraParams: Hashable, Sendable {
    /// Film exposure compensation in stops.
    var exposure: Float = 0
    /// 0...2, 1 is the stock's measured halation and scatter.
    var halation: Float = 1
    /// 0...2, 1 is the stock's measured granularity.
    var grain: Float = 1
}

enum SpektraError: LocalizedError {
    case packMissing(String), profile(String), simulation(String), render

    var errorDescription: String? {
        switch self {
        case .packMissing(let m): "Film data pack missing: \(m)"
        case .profile(let m): "Film profile failed to load: \(m)"
        case .simulation(let m): "Film simulation failed: \(m)"
        case .render: "Film rendering failed."
        }
    }
}

/// Owns the data pack, the loaded profiles, a few built simulations and the Metal pipeline.
/// Thread-safe: every call is serialised on one lock (renders share GPU tables and buffers).
nonisolated final class SpektraEngine: @unchecked Sendable {
    static let shared = SpektraEngine()

    /// Linear Rec.2020 (D65) — the engine's input and output space.
    static let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!

    private let lock = NSLock()
    private let resourceDir: String
    private var pack: OpaquePointer?
    private var profiles: [String: OpaquePointer] = [:]
    private var names: [String: String] = [:]
    private var sims: [SimEntry] = []

    /// A built simulation and its GPU tables; the tables borrow the simulation's storage,
    /// so they go first.
    private final class SimEntry {
        let key: String
        let sim: OpaquePointer
        var tables: SpektraGPUTables?
        init(key: String, sim: OpaquePointer, tables: SpektraGPUTables?) {
            self.key = key; self.sim = sim; self.tables = tables
        }
        deinit {
            tables = nil
            sf_sim_free(sim)
        }
    }
    private var metal: SpektraMetal?
    private var metalFailed = false

    /// Every filming stock in the pack, grouped colour negative / slide / black & white.
    let stocks: [SpektraStock]

    private init() {
        resourceDir = Bundle.main.resourcePath ?? ""
        var found: [SpektraStock] = []
        var names: [String: String] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(atPath: resourceDir)) ?? []
        for file in files.sorted() where file.hasSuffix(".json") && file != "pack.json" {
            let stem = String(file.dropLast(5))
            var err: UnsafeMutablePointer<CChar>?
            guard let p = sf_profile_load("\(resourceDir)/\(file)", 0, &err) else { free(err); continue }
            defer { sf_profile_free(p) }
            let name = String(cString: sf_profile_name(p))
            names[stem] = name
            guard String(cString: sf_profile_stage(p)) == "filming" else { continue }
            let positive = String(cString: sf_profile_type(p)) == "positive"
            let bw = sf_profile_channel_model(p).map { String(cString: $0) } == "bw"
            var paper = sf_profile_target_print(p).map { String(cString: $0) }
            if !positive && paper == nil { paper = bw ? "kodak_2302" : "kodak_portra_endura" }
            if positive { paper = nil }
            found.append(SpektraStock(id: stem, name: name,
                                      kind: bw ? .blackAndWhite : (positive ? .slide : .negative),
                                      paper: paper))
        }
        let order: [SpektraStock.Kind: Int] = [.negative: 0, .slide: 1, .blackAndWhite: 2]
        stocks = found.sorted { (order[$0.kind]!, $0.name) < (order[$1.kind]!, $1.name) }
        self.names = names
    }

    func displayName(of profile: String?) -> String {
        guard let profile else { return "—" }
        return names[profile] ?? profile
    }

    // MARK: Rendering

    /// Runs the full film → print → scan chain over `image` (any colour space; converted to
    /// linear Rec.2020). `fullLongEdge` is the long edge, in pixels, of the full-resolution
    /// frame `image` stands for: it sets the film's micrometres per pixel, so grain, halation
    /// and coupler diffusion keep their physical size whatever the render size.
    /// `cropFraction`: when `image` is a crop, its long edge as a fraction of the full frame's.
    func render(_ image: CIImage, stock: SpektraStock, params: SpektraParams,
                fullLongEdge: CGFloat, cropFraction: CGFloat = 1, context: CIContext) throws -> CIImage {
        lock.lock(); defer { lock.unlock() }

        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0 else { throw SpektraError.render }

        var look = sf_look_t()
        sf_look_defaults(&look)
        look.exposure_ev = params.exposure
        look.halation_amount = params.halation
        look.scatter_amount = min(params.halation, 1)
        look.grain_amount = params.grain
        look.grain_on = params.grain > 0.001 ? 1 : 0
        look.halation_on = params.halation > 0.001 ? 1 : 0
        if stock.paper == nil {
            look.scan_film = 1
            look.scan_black_correction = 1
            look.scan_white_correction = 1
        }
        let (sim, tables) = try simulation(for: stock, look: look)

        let fraction = min(max(cropFraction, 0.01), 1)
        let longEdge = Float(max(fullLongEdge, CGFloat(max(w, h)) / fraction))
        // render pixels per full-resolution pixel
        let previewScale = Float(max(w, h)) / (longEdge * Float(fraction))
        // stable per stock, so the grain pattern of a preview matches the export
        let salt = stock.id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        let bytes = w * h * 16
        let space = Self.colorSpace

        if let metal = metalEngine(), let tables,
           let input = metal.device.makeBuffer(length: bytes, options: .storageModeShared) {
            context.render(image, toBitmap: input.contents(), rowBytes: w * 16,
                           bounds: extent, format: .RGBAf, colorSpace: space)
            let output = try metal.render(sim: sim, tables: tables, look: look, input: input,
                                          width: w, height: h, longEdge: longEdge,
                                          previewScale: previewScale, salt: salt)
            let data = Data(bytesNoCopy: output.contents(), count: bytes,
                            deallocator: .custom { _, _ in withExtendedLifetime(output) {} })
            return CIImage(bitmapData: data, bytesPerRow: w * 16, size: extent.size,
                           format: .RGBAf, colorSpace: space)
                .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        }

        // CPU fallback (no Metal device)
        var pixels = [Float](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &pixels, rowBytes: w * 16, bounds: extent,
                       format: .RGBAf, colorSpace: space)
        let rc = pixels.withUnsafeMutableBufferPointer { buf in
            sf_render_cpu(sim, &look, buf.baseAddress, buf.baseAddress, Int32(w), Int32(h),
                          longEdge, previewScale, salt)
        }
        guard rc == 0 else { throw SpektraError.render }
        return CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: w * 16,
                       size: extent.size, format: .RGBAf, colorSpace: space)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
    }

    /// Largest pixel count a GPU render can take with the memory left to the app
    /// (about six full-frame float buffers are live at once).
    func maxRenderPixels() -> Int {
        let available = Int(os_proc_available_memory())
        guard available > 0 else { return 24_000_000 } // macOS / unknown: no limit in practice
        var limit = available * 6 / 10 / (16 * 6)
        if let device = metal?.device ?? MTLCreateSystemDefaultDevice() {
            limit = min(limit, device.maxBufferLength / 16)
        }
        return max(limit, 1_000_000)
    }

    // MARK: Caches

    private func metalEngine() -> SpektraMetal? {
        if metal == nil && !metalFailed {
            do { metal = try SpektraMetal() } catch { metalFailed = true }
        }
        return metal
    }

    private func loadPack() throws -> OpaquePointer {
        if let pack { return pack }
        var err: UnsafeMutablePointer<CChar>?
        guard let p = sf_pack_load(resourceDir, &err, nil) else {
            defer { free(err) }
            throw SpektraError.packMissing(err.map { String(cString: $0) } ?? "pack.json")
        }
        pack = p
        return p
    }

    private func profile(_ id: String) throws -> OpaquePointer {
        if let p = profiles[id] { return p }
        var err: UnsafeMutablePointer<CChar>?
        guard let p = sf_profile_load("\(resourceDir)/\(id).json", 0, &err) else {
            defer { free(err) }
            throw SpektraError.profile(err.map { String(cString: $0) } ?? id)
        }
        profiles[id] = p
        return p
    }

    /// Simulations depend on the stock pair and the sim-level look fields (exposure, scan mode);
    /// the spatial fields are read at render time. Keeps the four most recent.
    private func simulation(for stock: SpektraStock, look: sf_look_t) throws -> (OpaquePointer, SpektraGPUTables?) {
        let key = "\(stock.id)|\(stock.paper ?? "-")|\(look.exposure_ev)|\(look.scan_film)"
        if let i = sims.firstIndex(where: { $0.key == key }) {
            let hit = sims.remove(at: i)
            sims.append(hit)
            return (hit.sim, hit.tables)
        }
        let pack = try loadPack()
        let film = try profile(stock.id)
        let paper = try stock.paper.map(profile)
        var look = look
        var err: UnsafeMutablePointer<CChar>?
        guard let sim = sf_look_build_sim(pack, film, paper, &look, &err) else {
            defer { free(err) }
            throw SpektraError.simulation(err.map { String(cString: $0) } ?? stock.name)
        }
        let tables = metalEngine().flatMap { try? SpektraGPUTables(sim: sim, device: $0.device) }
        sims.append(SimEntry(key: key, sim: sim, tables: tables))
        if sims.count > 4 { sims.removeFirst() }
        return (sim, tables)
    }
}
