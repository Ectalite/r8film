import SwiftUI
import UIKit
import Observation
import NetworkExtension

@MainActor @Observable
final class CameraViewModel {
    enum Phase: Equatable {
        case idle, connecting, ready, failed(String)
    }

    /// How to reach the camera: Canon's smartphone connection (PTP/IP, fast) or CCAPI.
    enum Link: String, CaseIterable, Identifiable {
        case smartphone, ccapi
        var id: String { rawValue }
    }

    var link: Link = Link(rawValue: UserDefaults.standard.string(forKey: "cameraLink") ?? "") ?? .smartphone {
        didSet { UserDefaults.standard.set(link.rawValue, forKey: "cameraLink") }
    }
    var address: String = UserDefaults.standard.string(forKey: "cameraAddress") ?? ""
    /// Smartphone link: start the camera's own Wi-Fi over Bluetooth instead of using a home network.
    var useCameraWifi: Bool = UserDefaults.standard.object(forKey: "useCameraWifi") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useCameraWifi, forKey: "useCameraWifi") }
    }
    /// While connecting: what is happening, or what the user has to do (join a network by hand).
    var connectStep: String?
    var phase: Phase = .idle
    var directories: [String] = []
    var selectedDirectory: String?
    var files: [CameraFile] = []
    /// Built-in film simulations followed by imported .cube files.
    var looks: [FilmLook] = SpektraEngine.shared.stocks.map(FilmLook.stock) + FilmPreset.all.map(FilmLook.preset)
    var isLoadingPage = false
    var statusMessage: String?
    var exportProgress: Double?
    /// Multi-photo download from the library's select mode: photos finished, and how many in all.
    private(set) var batchProgress: (done: Int, total: Int)?
    @ObservationIgnored private var batchTask: Task<Void, Never>?

    private(set) var client: (any CameraBackend)?
    /// The camera network this app joined, removed again on disconnect.
    @ObservationIgnored private var joinedSSID: String?
    let processor = FilmProcessor()
    @ObservationIgnored private var nextPage = 0
    @ObservationIgnored private var activeDownloads = 0
    @ObservationIgnored private let thumbs = NSCache<NSString, UIImage>()
    /// Display-size JPEGs already fetched, so swiping back to a photo doesn't ask the camera again.
    @ObservationIgnored private let displays: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 30
        return cache
    }()
    /// The look last used in the photo view, kept while swiping and between photos.
    @ObservationIgnored var detailSettings = FilmSettings()

    // MARK: Connection & browsing

    func connect() async {
        UserDefaults.standard.set(address, forKey: "cameraAddress")
        phase = .connecting
        defer { connectStep = nil }
        do {
            let (backend, dirs) = try await open()
            client = backend
            directories = dirs
            phase = .ready
            if let newest = directories.last { await select(directory: newest) }
        } catch {
            phase = .failed(error.localizedDescription)
            await endCameraWifi()
        }
    }

    private func open() async throws -> (any CameraBackend, [String]) {
        switch link {
        case .smartphone where useCameraWifi:
            connectStep = "Starting the camera's Wi-Fi over Bluetooth…"
            let wifi = try await CanonBluetooth.shared.startWifi()
            let joined = await join(wifi)
            // On its own network the R8 expects the GUID bytes in the opposite order, and Canon's
            // remote mode. The camera waits about 60 s for the phone before giving up.
            let camera = PTPIPCamera(host: wifi.address, guid: Data(PTPIdentity.guid.reversed()),
                                     remoteMode: true, connectRetry: joined ? 30 : 55)
            if joined { connectStep = "Connecting to \(wifi.ssid)…" }
            try await camera.open()
            return (camera, try await camera.directories())
        case .smartphone:
            guard let host = PTPIPCamera.host(from: address) else { throw AppError.badAddress }
            let camera = PTPIPCamera(host: host, guid: Data(PTPIdentity.guid.reversed()))   // the camera expects the Bluetooth GUID byte-reversed on PTP/IP
            try await camera.open()
            return (camera, try await camera.directories())
        case .ccapi:
            let candidates = CCAPIClient.candidateURLs(from: address)
            var lastError: Error = AppError.badAddress
            for base in candidates {   // e.g. HTTPS on 443 first, then HTTP on 8080
                let client = CCAPIClient(baseURL: base)
                do {
                    return (client, try await client.directories())
                } catch {
                    lastError = error
                }
            }
            throw lastError
        }
    }

    /// Joins the camera's network. Returns false when the user has to join it in Settings
    /// (for example when the app is signed without the Hotspot Configuration entitlement).
    private func join(_ wifi: CameraWifi) async -> Bool {
        connectStep = "Joining \(wifi.ssid)…"
        let configuration = NEHotspotConfiguration(ssid: wifi.ssid, passphrase: wifi.passphrase, isWEP: false)
        configuration.joinOnce = true
        do {
            try await NEHotspotConfigurationManager.shared.apply(configuration)
            joinedSSID = wifi.ssid
            return true
        } catch let error as NSError where error.domain == NEHotspotConfigurationErrorDomain
                    && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
            joinedSSID = wifi.ssid
            return true
        } catch {
            UIPasteboard.general.string = wifi.passphrase   // ready to paste in Settings
            connectStep = "In Settings › Wi-Fi, join \(wifi.ssid). Its password (\(wifi.passphrase)) is copied: just paste it. Then come back within a minute.\n(iOS: \(Self.hotspotReason(error)))"
            return false
        }
    }

    /// Why iOS refused to join the network for us. "internal" is what an app gets when it is
    /// signed without the Hotspot Configuration entitlement.
    private static func hotspotReason(_ error: Error) -> String {
        let error = error as NSError
        guard error.domain == NEHotspotConfigurationErrorDomain,
              let code = NEHotspotConfigurationError(rawValue: error.code) else { return error.localizedDescription }
        let name: String
        switch code {
        case .internal: name = "internal error, usually a missing Hotspot entitlement"
        case .userDenied: name = "join refused"
        case .invalidWPAPassphrase: name = "invalid password"
        case .applicationIsNotInForeground: name = "app not in foreground"
        case .systemConfiguration: name = "blocked by a configuration profile"
        default: name = error.localizedDescription
        }
        return "code \(error.code), \(name)"
    }

    /// Stops the camera's Wi-Fi and leaves its network.
    private func endCameraWifi() async {
        CanonBluetooth.shared.stopWifi()
        if let ssid = joinedSSID {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            joinedSSID = nil
        }
    }

    func disconnect() {
        let old = client
        Task {
            await old?.close()   // close the PTP/IP session before the camera's Wi-Fi goes away
            await endCameraWifi()
        }
        client = nil
        files = []
        directories = []
        phase = .idle
    }

    func select(directory: String) async {
        guard let client else { return }
        selectedDirectory = directory
        files = []
        nextPage = await client.pageCount(directory: directory)
        await loadMore()
    }

    /// Pages are loaded newest-first (highest page number first).
    func loadMore() async {
        guard let client, let directory = selectedDirectory, nextPage >= 1, !isLoadingPage else { return }
        isLoadingPage = true
        defer { isLoadingPage = false }
        do {
            let page = try await client.files(in: directory, page: nextPage)
            nextPage -= 1
            files += page.filter(\.isStill).sorted { $0.name > $1.name }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func thumbnail(for file: CameraFile) async -> UIImage? {
        if let hit = thumbs.object(forKey: file.id as NSString) { return hit }
        // The camera serves requests one after another over a slow link: thumbnails wait
        // until a running download is done instead of eating into its bandwidth.
        while activeDownloads > 0 {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return nil }
        }
        guard let client,
              let data = try? await client.thumbnail(file),
              let image = UIImage(data: data) else { return nil }
        thumbs.setObject(image, forKey: file.id as NSString)
        return image
    }

    /// The grid thumbnail if it was already downloaded, without asking the camera.
    func cachedThumbnail(for file: CameraFile) -> UIImage? {
        thumbs.object(forKey: file.id as NSString)
    }

    /// The display-size JPEG if it was already fetched, without asking the camera.
    func cachedDisplayJPEG(for file: CameraFile) -> Data? {
        displays.object(forKey: file.id as NSString) as Data?
    }

    func displayJPEG(for file: CameraFile) async throws -> Data {
        if let hit = displays.object(forKey: file.id as NSString) { return hit as Data }
        guard let client else { throw AppError.badAddress }
        let data = try await client.previewJPEG(file)
        displays.setObject(data as NSData, forKey: file.id as NSString)
        return data
    }

    // MARK: Looks

    func reloadLooks() {
        looks = SpektraEngine.shared.stocks.map(FilmLook.stock) + FilmPreset.all.map(FilmLook.preset) + LUTLibrary.entries().map(FilmLook.lut)
    }

    func importLooks(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { try LUTLibrary.importFile(url) } catch { statusMessage = error.localizedDescription }
        }
        reloadLooks()
    }

    // MARK: Saving

    /// The untouched original, from the download cache or else downloaded into it
    /// (Caches, not Photos), reporting progress.
    func downloadOriginal(_ file: CameraFile) async throws -> URL {
        if let cached = DownloadCache.shared.cachedURL(for: file) { return cached }
        guard let client else { throw AppError.badAddress }
        exportProgress = 0
        activeDownloads += 1
        defer { exportProgress = nil; activeDownloads -= 1 }
        let temp = try await client.download(file) { [weak self] value in
            Task { @MainActor [weak self] in
                // Ignore late updates that arrive after the download finished.
                if let self, let current = self.exportProgress, current < 1 { self.exportProgress = min(value, 0.99) }
            }
        }
        return try DownloadCache.shared.store(temp, for: file)
    }

    /// Downloads the original into the app's cache, where the Film Lab can open it.
    func download(_ file: CameraFile) async {
        do {
            _ = try await downloadOriginal(file)
            statusMessage = "Downloaded \(file.name). Open it from Film Lab › Camera downloads."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Downloads several originals into the cache, one after another (the camera serves one transfer at a time).
    func download(_ files: [CameraFile]) async {
        guard !files.isEmpty, batchProgress == nil else { return }
        statusMessage = nil
        let task = Task { [weak self] in
            guard let self else { return }
            var saved = 0
            for (index, file) in files.enumerated() {
                if Task.isCancelled { break }
                self.batchProgress = (index, files.count)
                if (try? await self.downloadOriginal(file)) != nil { saved += 1 }
            }
            self.batchProgress = nil
            // Success shows in the grid's badges; only say something when it didn't all work.
            if saved < files.count {
                self.statusMessage = Task.isCancelled
                    ? "Stopped after \(saved) of \(files.count) photos."
                    : "Downloaded \(saved) of \(files.count) photos; \(files.count - saved) failed."
            }
        }
        batchTask = task
        await task.value
        batchTask = nil
    }

    func cancelBatch() { batchTask?.cancel() }

    /// Downloads the original, develops it (RAW pipeline), applies the film simulation, saves a JPEG to Photos.
    func saveWithLook(_ file: CameraFile, settings: FilmSettings) async {
        do {
            let url = try await downloadOriginal(file)
            exportProgress = 1
            defer { exportProgress = nil }
            let jpeg = try await processor.render(fileURL: url, isRAW: file.isRAW, settings: settings)
            let stem = url.deletingPathExtension().lastPathComponent
            try await PhotoSaver.save(jpeg: jpeg, name: "\(stem)_film.jpg")
            statusMessage = "Saved \(stem)_film.jpg to Photos."
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}
