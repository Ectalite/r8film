import Foundation

/// Minimal client for Canon's Camera Control API (CCAPI): HTTPS on port 443 or HTTP on
/// port 8080, depending on how CCAPI was set up on the camera.
actor CCAPIClient {
    enum Kind: String, Sendable {
        case thumbnail, display, embedded, info
    }

    let baseURL: URL
    private let session: URLSession
    private(set) var apiRoot = "/ccapi/ver110"

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 2   // cameras dislike many parallel requests
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config, delegate: CameraTrust(), delegateQueue: nil)
    }

    /// Addresses to try for what the user typed, most likely first:
    /// "192.168.1.2" → https :443, then http :8080; "192.168.1.2:443" → https;
    /// "192.168.1.2:8080" → http; an explicit "http://" or "https://" is kept.
    static func candidateURLs(from input: String) -> [URL] {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitScheme = text.contains("://")
        guard var comps = URLComponents(string: explicitScheme ? text : "https://" + text),
              let host = comps.host, !host.isEmpty else { return [] }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        func make(_ scheme: String, _ port: Int) -> URL? {
            var c = comps
            c.scheme = scheme
            c.port = port
            return c.url
        }
        let scheme = comps.scheme?.lowercased()
        switch (explicitScheme ? scheme : nil, comps.port) {
        case ("https", let port): return [make("https", port ?? 443)].compactMap { $0 }
        case ("http", let port): return [make("http", port ?? 8080)].compactMap { $0 }
        case (_, 443?): return [make("https", 443)].compactMap { $0 }
        case (_, 8080?): return [make("http", 8080)].compactMap { $0 }
        case (_, let port?): return [make("https", port), make("http", port)].compactMap { $0 }
        default: return [make("https", 443), make("http", 8080)].compactMap { $0 }
        }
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
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)  // see CameraTrust
            self.session = session
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        CameraTrust.evaluate(challenge)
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

/// CCAPI over HTTPS uses a certificate issued by the camera's own Canon CA, which iOS does not
/// know, so the default check rejects it. The app accepts it, but only for cameras on the local
/// network (private IPv4 ranges, link-local, .local names): nothing on the internet is affected.
final class CameraTrust: NSObject, URLSessionDelegate, Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.evaluate(challenge)
    }

    static func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, isLocal(space.host) else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    static func isLocal(_ host: String) -> Bool {
        if host.lowercased().hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }
}

// MARK: - CameraBackend

extension CCAPIClient: CameraBackend {
    func directories() async throws -> [String] {
        var dirs: [String] = []
        for storage in try await connect() { dirs += try await list(storage) }
        return dirs.sorted()
    }

    func files(in directory: String, page: Int) async throws -> [CameraFile] {
        try await list(directory, page: page).map(CameraFile.init(path:))
    }

    func thumbnail(_ file: CameraFile) async throws -> Data {
        try await data(for: file, kind: .thumbnail)
    }

    func previewJPEG(_ file: CameraFile) async throws -> Data {
        try await data(for: file, kind: .display)
    }

    func close() async {}
    /// Plain HTTP: nothing to keep alive.
    func isAlive() async -> Bool { true }
}
