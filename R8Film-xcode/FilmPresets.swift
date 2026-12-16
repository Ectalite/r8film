import CoreGraphics
import Foundation
import simd

/// A built-in film simulation, described by a handful of parameters and baked into a 3D LUT on demand.
/// All maths happens in gamma-encoded sRGB (0...1), like the .cube packs.
nonisolated struct FilmPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let summary: String
    /// S-curve strength (0 = linear, ~0.8 = very punchy).
    var contrast: Float = 0.3
    /// Raises the black point (faded / matte shadows).
    var fade: Float = 0
    /// Lowers the white point (soft, rolled-off highlights).
    var highlightRoll: Float = 0
    /// 1 = unchanged, < 1 = muted, > 1 = vivid.
    var saturation: Float = 1
    /// Extra desaturation of the brightest tones (typical of negative film).
    var highlightDesat: Float = 0
    /// Positive = warmer, negative = cooler.
    var warmth: Float = 0
    /// Positive = magenta, negative = green.
    var tint: Float = 0
    /// Colour added to the shadows / highlights (split toning).
    var shadowTone = SIMD3<Float>(0, 0, 0)
    var highlightTone = SIMD3<Float>(0, 0, 0)
    /// Black & white conversion with the given channel mix (nil = colour).
    var monoMix: SIMD3<Float>? = nil
    /// Grain amount the look is suggested with (0...1).
    var suggestedGrain: Float = 0.15

    func transform(_ input: SIMD3<Float>) -> SIMD3<Float> {
        var c = input
        let lumaWeights = SIMD3<Float>(0.2126, 0.7152, 0.0722)

        if let monoMix {
            let l = simd_dot(c, monoMix / (monoMix.x + monoMix.y + monoMix.z))
            c = SIMD3(repeating: l)
        } else {
            // White balance shift.
            c += SIMD3(warmth * 0.05, -tint * 0.03, -warmth * 0.05)
            // Saturation, with highlights pulled towards neutral.
            let l = simd_dot(c, lumaWeights)
            let sat = saturation * (1 - highlightDesat * l * l)
            c = SIMD3(repeating: l) + (c - SIMD3(repeating: l)) * sat
        }

        // Per-channel S-curve: y = x - k * sin(2πx) / 2π keeps 0 and 1 fixed and stays monotonic for k < 1.
        c = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1))
        let twoPi = Float.pi * 2
        c = SIMD3(
            c.x - contrast * sin(twoPi * c.x) / twoPi,
            c.y - contrast * sin(twoPi * c.y) / twoPi,
            c.z - contrast * sin(twoPi * c.z) / twoPi
        )

        // Split toning, weighted by luminance.
        let l = simd_dot(c, lumaWeights)
        let shadowWeight = (1 - l) * (1 - l)
        let highlightWeight = l * l
        c += shadowTone * shadowWeight + highlightTone * highlightWeight

        // Fade / highlight roll-off.
        c = SIMD3(repeating: fade) + c * (1 - fade - highlightRoll)
        return simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1))
    }

    /// Bakes the preset into a cube (RGBA float32, red fastest) for CIColorCubeWithColorSpace.
    func makeLUT(dimension: Int = 33) -> FilmLUT {
        var values = [Float]()
        values.reserveCapacity(dimension * dimension * dimension * 4)
        let step = 1 / Float(dimension - 1)
        for b in 0..<dimension {
            for g in 0..<dimension {
                for r in 0..<dimension {
                    let out = transform(SIMD3(Float(r) * step, Float(g) * step, Float(b) * step))
                    values.append(contentsOf: [out.x, out.y, out.z, 1])
                }
            }
        }
        return FilmLUT(dimension: dimension, data: values.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

extension FilmPreset {
    nonisolated static let all: [FilmPreset] = [
        FilmPreset(id: "portrait400", name: "Portrait 400", summary: "Soft, warm colour negative made for skin tones",
                   contrast: 0.2, fade: 0.03, highlightRoll: 0.04, saturation: 0.88, highlightDesat: 0.35,
                   warmth: 0.35, tint: 0.1,
                   shadowTone: SIMD3(-0.005, 0.005, 0.02), highlightTone: SIMD3(0.03, 0.015, -0.015),
                   suggestedGrain: 0.15),
        FilmPreset(id: "gold200", name: "Gold 200", summary: "Warm, nostalgic consumer film",
                   contrast: 0.35, fade: 0.04, highlightRoll: 0.03, saturation: 1.1, highlightDesat: 0.2,
                   warmth: 0.7,
                   shadowTone: SIMD3(0.0, 0.005, 0.01), highlightTone: SIMD3(0.035, 0.025, -0.035),
                   suggestedGrain: 0.25),
        FilmPreset(id: "vivid100", name: "Vivid 100", summary: "Punchy slide film with deep blues",
                   contrast: 0.6, saturation: 1.3, highlightDesat: 0.1,
                   shadowTone: SIMD3(-0.01, -0.005, 0.03), highlightTone: SIMD3(0.01, 0.01, 0.0),
                   suggestedGrain: 0.08),
        FilmPreset(id: "chrome", name: "Chrome", summary: "Muted colours, hard shadows, documentary feel",
                   contrast: 0.45, fade: 0.015, saturation: 0.72, highlightDesat: 0.2,
                   warmth: 0.1,
                   shadowTone: SIMD3(-0.005, 0.01, 0.02), highlightTone: SIMD3(0.02, 0.01, -0.01),
                   suggestedGrain: 0.12),
        FilmPreset(id: "green400", name: "Green 400", summary: "Cool consumer film with green shadows",
                   contrast: 0.35, fade: 0.03, highlightRoll: 0.02, saturation: 1.05, highlightDesat: 0.25,
                   warmth: -0.1, tint: -0.25,
                   shadowTone: SIMD3(-0.015, 0.025, 0.01), highlightTone: SIMD3(0.015, 0.015, -0.01),
                   suggestedGrain: 0.25),
        FilmPreset(id: "cine800t", name: "Cine 800T", summary: "Tungsten cinema stock: teal shadows, warm lights",
                   contrast: 0.3, fade: 0.035, highlightRoll: 0.03, saturation: 0.95, highlightDesat: 0.2,
                   warmth: -0.45,
                   shadowTone: SIMD3(-0.03, 0.02, 0.045), highlightTone: SIMD3(0.05, 0.015, -0.02),
                   suggestedGrain: 0.35),
        FilmPreset(id: "expired", name: "Expired", summary: "Faded blacks, shifted colours, lots of character",
                   contrast: 0.1, fade: 0.1, highlightRoll: 0.07, saturation: 0.78, highlightDesat: 0.3,
                   warmth: 0.25, tint: 0.2,
                   shadowTone: SIMD3(0.0, 0.025, 0.035), highlightTone: SIMD3(0.045, 0.02, -0.03),
                   suggestedGrain: 0.4),
        FilmPreset(id: "mono400", name: "Mono 400", summary: "Classic black & white, balanced contrast",
                   contrast: 0.45, fade: 0.02, highlightRoll: 0.01,
                   monoMix: SIMD3(0.3, 0.59, 0.11), suggestedGrain: 0.35),
        FilmPreset(id: "mono3200", name: "Mono 3200", summary: "Gritty high-contrast black & white",
                   contrast: 0.85, monoMix: SIMD3(0.45, 0.45, 0.1), suggestedGrain: 0.65),
    ]
}

/// Anything that can be selected as a look: a built-in preset or an imported .cube file.
nonisolated enum FilmLook: Identifiable, Hashable, Sendable {
    /// A physically simulated film stock (spektrafilm).
    case stock(SpektraStock)
    case preset(FilmPreset)
    case lut(LUTEntry)

    var id: String {
        switch self {
        case .stock(let s): "stock:\(s.id)"
        case .preset(let p): "preset:\(p.id)"
        case .lut(let e): "lut:\(e.id)"
        }
    }

    var name: String {
        switch self {
        case .stock(let s): s.name
        case .preset(let p): p.name
        case .lut(let e): e.name
        }
    }

    /// Label for the look picker chips: film stocks without the brand and format words
    /// ("Kodak Portra 800 (Push 1)" → "Portra 800 +1").
    var shortName: String {
        guard case .stock(let s) = self else { return name }
        var n = s.name
        for brand in ["Kodak ", "Fujifilm "] where n.hasPrefix(brand) { n.removeFirst(brand.count) }
        for cut in [" Negative Film", " Reversal Film"] {
            if let r = n.range(of: cut) { n = String(n[..<r.lowerBound]) }
        }
        return n.replacingOccurrences(of: " (Push ", with: " +").replacingOccurrences(of: ")", with: "")
    }

    var stock: SpektraStock? {
        if case .stock(let s) = self { s } else { nil }
    }

    /// Settings a freshly picked look starts from.
    static func startSettings(_ look: FilmLook?) -> FilmSettings {
        var settings = FilmSettings(look: look)
        switch look {
        case .stock: settings.grain = 0.5          // the stock's own granularity
        case .preset(let preset): settings.grain = preset.suggestedGrain
        default: break
        }
        return settings
    }

    /// Look picker thumbnails: the look at its defaults, without grain (invisible at that size).
    static func thumbnailSettings(_ look: FilmLook) -> FilmSettings {
        var settings = startSettings(look)
        settings.grain = 0
        return settings
    }
}

/// Everything needed to render an image with a film simulation.
/// Part of the frame to keep, as fractions of the image (origin top-left), independent of resolution.
nonisolated struct CropRect: Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    init(_ rect: CGRect) {
        self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    /// Covers (almost) the whole frame: nothing to crop.
    var isFull: Bool { width > 0.999 && height > 0.999 }

    /// In pixels of an image of this size, top-left origin.
    func pixels(width w: CGFloat, height h: CGFloat) -> CGRect {
        // round origin and size separately, so a square crop stays exactly square
        CGRect(x: (x * w).rounded(), y: (y * h).rounded(),
               width: (width * w).rounded(), height: (height * h).rounded())
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
    }
}

extension CGImage {
    /// The image cut to `crop` (no copy of the pixels).
    nonisolated func cropped(to crop: CropRect?) -> CGImage {
        guard let crop, !crop.isFull else { return self }
        return cropping(to: crop.pixels(width: CGFloat(width), height: CGFloat(height))) ?? self
    }
}

nonisolated struct FilmSettings: Hashable, Sendable {
    var look: FilmLook?
    /// Blend between the original (0) and the full look (1).
    var intensity: Float = 1
    /// 0...1
    var grain: Float = 0
    /// 0...1
    var vignette: Float = 0
    /// Film stocks only: exposure compensation in stops (-2...2).
    var exposure: Float = 0
    /// Film stocks only: halation and scatter, 0...1 (0.5 = as measured for the stock).
    var halation: Float = 0.5
    /// Framing; nil keeps the whole image. Applied before the look, so the vignette follows the crop.
    var crop: CropRect?

    var isNeutral: Bool { look == nil && grain == 0 && vignette == 0 && crop == nil }

    /// Film stocks: the slider grain (0...1, 0.5 = the stock's own) and halation map to 0...2.
    var spektraParams: SpektraParams {
        SpektraParams(exposure: exposure, halation: halation * 2, grain: grain * 2)
    }
}
