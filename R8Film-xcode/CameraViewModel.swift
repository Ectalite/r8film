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
    /// Multi-photo work from the library's select mode: files finished, how many in all,
    /// and whether they go to Photos or only into the download cache.
    private(set) var batchProgress: (done: Int, total: Int, toPhotos: Bool)?
    @ObservationIgnored private var batchTask: Task<Void, Never>?

    private(set) var client: (any CameraBackend)?
    /// Reconnecting after the app came back to the foreground and the camera no longer answered.
    private(set) var reconnecting = false
    /// Why the automatic reconnection failed; the library offers to try again.
    private(set) var connectionLost: String?
    /// Goes up with every new connection, so thumbnails that failed meanwhile are asked for again.
    private(set) var generation = 0
    /// The app is in the background: iOS gives a few seconds to keep answering the camera.
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundClose: Task<Void, Never>?
    /// The session was closed on purpose when the background time ran out.
    @ObservationIgnored private var closedInBackground = false
    @ObservationIgnored private var loadedPages = 0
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

    /// `waitForCamera`: keep trying for a while, e.g. until the smartphone connection is restarted on the camera.
    private func open(waitForCamera: Bool = false) async throws -> (any CameraBackend, [String]) {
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
            let camera = PTPIPCamera(host: host, guid: Data(PTPIdentity.guid.reversed()),   // the camera expects the Bluetooth GUID byte-reversed on PTP/IP
                                     connectRetry: waitForCamera ? 90 : 0)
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
        backgroundClose?.cancel()
        endBackgroundTask()
        reconnecting = false
        connectionLost = nil
        closedInBackground = false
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

    // MARK: Background & reconnection

    /// The app went to the background (e.g. to look at Photos). iOS suspends it within seconds, and a
    /// suspended app can't answer the camera's probes, so the camera would drop the link with Err 12.
    /// Keep the session going for the time iOS allows, then close it properly.
    func enteredBackground() {
        guard client != nil, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Camera connection") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
        let seconds = max(1, min(UIApplication.shared.backgroundTimeRemaining - 5, 25))
        backgroundClose = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            await self.closeForBackground()
            self.endBackgroundTask()
        }
    }

    private func closeForBackground() async {
        guard let old = client else { return }
        closedInBackground = true
        await old.close()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    /// Back in the foreground: keep the connection if the camera still answers, else reconnect.
    func becameActive() async {
        backgroundClose?.cancel()
        backgroundClose = nil
        endBackgroundTask()
        guard phase == .ready, !reconnecting, let client else { return }
        if !closedInBackground, await client.isAlive() { return }
        await reconnect()
    }

    /// Opens a new session and reloads the folder that was shown, without clearing the grid
    /// (thumbnails and downloads are cached by file path and stay valid).
    func reconnect() async {
        guard phase == .ready, !reconnecting else { return }
        reconnecting = true
        connectionLost = nil
        statusMessage = nil
        defer { reconnecting = false; connectStep = nil }
        let old = client
        client = nil
        await old?.close()
        await endCameraWifi()
        closedInBackground = false
        do {
            let (backend, dirs) = try await open(waitForCamera: true)
            client = backend
            directories = dirs
            generation += 1
            guard let directory = selectedDirectory, dirs.contains(directory) else {
                if let newest = dirs.last { await select(directory: newest) }
                return
            }
            // the same pages as before, newest first; new pictures taken meanwhile appear on top
            let pages = await backend.pageCount(directory: directory)
            var listing: [CameraFile] = []
            var page = pages
            while page >= 1, pages - page < max(loadedPages, 1) {
                listing += try await backend.files(in: directory, page: page).filter(\.isStill).sorted { $0.name > $1.name }
                page -= 1
            }
            files = listing
            nextPage = page
            loadedPages = pages - page
        } catch {
            connectionLost = error.localizedDescription
            await endCameraWifi()
        }
    }

    func select(directory: String) async {
        guard let client else { return }
        selectedDirectory = directory
        files = []
        loadedPages = 0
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
            loadedPages += 1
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
        await runBatch(files.map { [$0] }, toPhotos: false)
    }

    /// Downloads the originals (or takes them from the cache) and adds them to Photos untouched.
    /// The JPEG and RAW of one shot, both selected, become a single RAW+JPEG photo.
    func saveToPhotos(_ files: [CameraFile]) async {
        var shots: [[CameraFile]] = []
        var index: [String: Int] = [:]
        for file in files {
            let key = Self.shotKey(file)
            if let i = index[key] { shots[i].append(file) } else { index[key] = shots.count; shots.append([file]) }
        }
        await runBatch(shots, toPhotos: true)
    }

    /// Works through shots one after another; each shot is one or more files of the same photo.
    private func runBatch(_ shots: [[CameraFile]], toPhotos: Bool) async {
        let total = shots.reduce(0) { $0 + $1.count }
        guard total > 0, batchProgress == nil else { return }
        statusMessage = nil
        let task = Task { [weak self] in
            guard let self else { return }
            var done = 0, failed = 0
            for shot in shots {
                if Task.isCancelled { break }
                var urls: [URL] = []
                for file in shot {
                    if Task.isCancelled { break }
                    self.batchProgress = (done, total, toPhotos)
                    if let url = try? await self.downloadOriginal(file) { urls.append(url) } else { failed += 1 }
                    done += 1
                }
                if toPhotos, !Task.isCancelled, !urls.isEmpty {
                    do { try await PhotoSaver.save(originals: urls) } catch {
                        failed += urls.count
                        if case AppError.photosDenied = error { self.statusMessage = error.localizedDescription; break }
                    }
                }
            }
            self.batchProgress = nil
            // Success shows in the grid's badges (or in Photos); only say something when it didn't all work.
            guard self.statusMessage == nil else { return }
            let verb = toPhotos ? "Saved" : "Downloaded"
            if Task.isCancelled {
                self.statusMessage = "Stopped after \(done - failed) of \(total) files."
            } else if failed > 0 {
                self.statusMessage = "\(verb) \(total - failed) of \(total) files; \(failed) failed."
            }
        }
        batchTask = task
        await task.value
        batchTask = nil
    }

    /// Folder and file name without extension: IMG_0001.JPG and IMG_0001.CR3 are the same shot.
    private static func shotKey(_ file: CameraFile) -> String {
        (file.path as NSString).deletingPathExtension.lowercased()
    }

    /// The RAW of the same shot when the camera recorded RAW+JPEG (the file itself if it is the RAW).
    /// Film Lab and "Save with look" develop from it: more highlight and colour data than the JPEG.
    func preferredSource(for file: CameraFile) -> CameraFile {
        guard !file.isRAW else { return file }
        let key = Self.shotKey(file)
        return files.first { $0.isRAW && Self.shotKey($0) == key } ?? file
    }

    func cancelBatch() { batchTask?.cancel() }

    /// Downloads the original, develops it (RAW pipeline), applies the film simulation, saves a JPEG to Photos.
    /// Adds the untouched original of one photo to Photos (downloading it first if needed).
    func saveOriginalToPhotos(_ file: CameraFile) async {
        do {
            let url = try await downloadOriginal(file)
            try await PhotoSaver.save(originals: [url])
            statusMessage = "Saved \(file.name) to Photos."
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Uses the shot's RAW when there is one.
    func saveWithLook(_ shown: CameraFile, settings: FilmSettings) async {
        let file = preferredSource(for: shown)
        do {
            let url = try await downloadOriginal(file)
            exportProgress = 1
            defer { exportProgress = nil }
            let image = try await processor.render(fileURL: url, isRAW: file.isRAW, settings: settings)
            let name = "\(url.deletingPathExtension().lastPathComponent)_film.\(image.format.fileExtension)"
            try await PhotoSaver.save(image: image.data, name: name)
            statusMessage = "Saved \(name) to Photos."
        } catch {
            statusMessage = error.localizedDescription
        }
    }
}
