import SwiftUI
import UIKit
import Observation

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
    var phase: Phase = .idle
    var directories: [String] = []
    var selectedDirectory: String?
    var files: [CameraFile] = []
    /// Built-in film simulations followed by imported .cube files.
    var looks: [FilmLook] = SpektraEngine.shared.stocks.map(FilmLook.stock) + FilmPreset.all.map(FilmLook.preset)
    var isLoadingPage = false
    var statusMessage: String?
    var exportProgress: Double?

    private(set) var client: (any CameraBackend)?
    let processor = FilmProcessor()
    @ObservationIgnored private var nextPage = 0
    @ObservationIgnored private var activeDownloads = 0
    @ObservationIgnored private let thumbs = NSCache<NSString, UIImage>()

    // MARK: Connection & browsing

    func connect() async {
        UserDefaults.standard.set(address, forKey: "cameraAddress")
        phase = .connecting
        do {
            let (backend, dirs) = try await open()
            client = backend
            directories = dirs
            phase = .ready
            if let newest = directories.last { await select(directory: newest) }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func open() async throws -> (any CameraBackend, [String]) {
        switch link {
        case .smartphone:
            guard let host = PTPIPCamera.host(from: address) else { throw AppError.badAddress }
            let camera = PTPIPCamera(host: host)
            try await camera.open()
            CanonBluetooth.shared.stayConnected()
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

    func disconnect() {
        let old = client
        Task { await old?.close() }
        CanonBluetooth.shared.release()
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

    func displayJPEG(for file: CameraFile) async throws -> Data {
        guard let client else { throw AppError.badAddress }
        return try await client.previewJPEG(file)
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
