import Foundation
import ImageIO
import Observation
import UIKit

/// Originals downloaded from the camera, kept in the app's Caches folder (not in Photos).
/// iOS leaves Caches out of backups and may empty it when the device runs low on storage.
@MainActor @Observable
final class DownloadCache {
    nonisolated struct Item: Identifiable, Hashable, Sendable {
        let url: URL
        let date: Date
        let size: Int64
        var id: URL { url }
        var name: String { url.lastPathComponent }
        var isRAW: Bool { ["cr3", "cr2", "crw", "dng"].contains(url.pathExtension.lowercased()) }
    }

    static let shared = DownloadCache()

    /// Newest first.
    private(set) var items: [Item] = []
    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }

    nonisolated static let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("CameraDownloads", isDirectory: true)
    }()

    @ObservationIgnored private let thumbs = NSCache<NSURL, UIImage>()

    /// Settings toggle: empty the cache once the app has been closed.
    static let clearOnCloseKey = "downloads.clearOnClose"
    private var clearOnClose: Bool { UserDefaults.standard.bool(forKey: Self.clearOnCloseKey) }

    private init() {
        reload()
        // iOS rarely says goodbye: it usually ends a suspended app without running any code.
        // This covers the cases where it does (e.g. some swipe-aways); launch() covers the rest.
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if DownloadCache.shared.clearOnClose { DownloadCache.shared.clear() }
            }
        }
    }

    /// Called once per process start. A fresh launch means the previous session ended
    /// (closed by iOS after being in the background, swiped away, or a restart), so with the
    /// option on, the previous session's downloads go.
    func launch() {
        if clearOnClose { clear() }
    }

    /// Cached copy of a camera file: Caches/CameraDownloads/<folder>/<name>, e.g. 100CANON/IMG_0001.CR3.
    nonisolated static func url(for file: CameraFile) -> URL {
        let folder = URL(fileURLWithPath: file.path).deletingLastPathComponent().lastPathComponent
        return directory.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(file.name)
    }

    /// Observable: views reading this refresh when the cache changes.
    func contains(_ file: CameraFile) -> Bool {
        // the enumerator may report /private/var/... for /var/...: compare resolved paths
        let path = Self.url(for: file).resolvingSymlinksInPath().path
        return items.contains { $0.url.resolvingSymlinksInPath().path == path }
    }

    func cachedURL(for file: CameraFile) -> URL? {
        let url = Self.url(for: file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Moves a finished download into the cache and returns its new location.
    func store(_ downloaded: URL, for file: CameraFile) throws -> URL {
        let fm = FileManager.default
        let target = Self.url(for: file)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: downloaded, to: target)
        reload()
        return target
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(at: item.url)
        thumbs.removeObject(forKey: item.url as NSURL)
        reload()
    }

    func clear() {
        try? FileManager.default.removeItem(at: Self.directory)
        thumbs.removeAllObjects()
        reload()
    }

    func reload() {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .totalFileAllocatedSizeKey]
        let files = FileManager.default.enumerator(at: Self.directory, includingPropertiesForKeys: keys)?
            .compactMap { $0 as? URL } ?? []
        items = files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return Item(url: url, date: values.contentModificationDate ?? .distantPast,
                        size: Int64(values.totalFileAllocatedSize ?? 0))
        }
        .sorted { $0.date > $1.date }
    }

    /// Small preview from the file's embedded thumbnail (CR3 files carry one).
    func thumbnail(for item: Item) async -> UIImage? {
        if let hit = thumbs.object(forKey: item.url as NSURL) { return hit }
        let url = item.url
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(UIImage.init(cgImage:))
        }.value
        if let image { thumbs.setObject(image, forKey: item.url as NSURL) }
        return image
    }
}
