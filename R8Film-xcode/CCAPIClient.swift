import Foundation

/// Minimal client for Canon's Camera Control API (CCAPI), HTTP on port 8080.
actor CCAPIClient {
    enum Kind: String, Sendable {
        case thumbnail, display, embedded, info
    }

    private let baseURL: URL
    private let session: URLSession
    private(set) var apiRoot = "/ccapi/ver110"

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 2   // cameras dislike many parallel requests
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Accepts "192.168.1.2", "192.168.1.2:8080" or "http://192.168.1.2:8080/ccapi".
    static func baseURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        guard var comps = URLComponents(string: text),
              let host = comps.host, !host.isEmpty else { return nil }
        comps.scheme = "http"
        comps.path = ""
        comps.query = nil
        if comps.port == nil { comps.port = 8080 }
        return comps.url
    }

    private func url(_ path: String, query: [String: String] = [:]) -> URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        comps.path = path
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comps.url
    }

    private func get(_ path: String, query: [String: String] = [:]) async throws -> Data {
        guard let url = url(path, query: query) else { throw AppError.badAddress }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AppError.http(http.statusCode)
        }
        return data
    }

    /// Finds the newest API version that exposes /contents and returns the storage paths
    /// (e.g. ["/ccapi/ver110/contents/sd"]).
    func connect() async throws -> [String] {
        let root = try await get("/ccapi")
        let json = (try? JSONSerialization.jsonObject(with: root)) as? [String: Any]
        let versions = (json?.keys.filter { $0.hasPrefix("ver") }.sorted(by: >)) ?? ["ver110", "ver100"]
        for version in versions {
            if let data = try? await get("/ccapi/\(version)/contents"),
               let list = try? JSONDecoder().decode(PathList.self, from: data) {
                apiRoot = "/ccapi/\(version)"
                return list.path
            }
        }
        throw AppError.noContentsAPI
    }

    /// Lists a storage (-> directories) or a directory (-> files). Directories are paged from ver110 on.
    func list(_ path: String, page: Int? = nil) async throws -> [String] {
        var query: [String: String] = [:]
        if let page, apiRoot != "/ccapi/ver100" { query["page"] = String(page) }
        let data = try await get(path, query: query)
        return try JSONDecoder().decode(PathList.self, from: data).path
    }

    func pageCount(directory: String) async -> Int {
        guard apiRoot != "/ccapi/ver100",
              let data = try? await get(directory, query: ["kind": "number"]),
              let info = try? JSONDecoder().decode(PageInfo.self, from: data)
        else { return 1 }
        return max(info.pagenumber ?? 1, 1)
    }

    func data(for file: CameraFile, kind: Kind) async throws -> Data {
        try await get(file.path, query: ["kind": kind.rawValue])
    }

    /// Downloads the full original into the temp directory.
    func download(_ file: CameraFile, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let url = url(file.path) else { throw AppError.badAddress }
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
        return try await FileDownloader(destination: destination, onProgress: progress).run(url: url)
    }
}

/// One-shot delegate-based downloader that reports progress.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?

    init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(.failure(AppError.http(http.statusCode)))
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        session?.finishTasksAndInvalidate()
        continuation.resume(with: result)
    }
}
