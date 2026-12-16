import Foundation
import Network

/// What the library and detail views need from a camera, whatever the connection.
nonisolated protocol CameraBackend: Actor {
    /// Picture folders, e.g. "/ccapi/ver120/contents/sd/100CANON" or "/DCIM/100CANON".
    func directories() async throws -> [String]
    /// Pages of a folder; the highest page holds the newest files.
    func pageCount(directory: String) async -> Int
    func files(in directory: String, page: Int) async throws -> [CameraFile]
    func thumbnail(_ file: CameraFile) async throws -> Data
    /// A screen-size JPEG for the detail view.
    func previewJPEG(_ file: CameraFile) async throws -> Data
    /// The original file, downloaded into the temporary directory.
    func download(_ file: CameraFile, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    func close() async
    /// Whether the camera still answers (e.g. after the app was suspended).
    func isAlive() async -> Bool
}

// MARK: - Identity

/// How this iPhone introduces itself to the camera. The GUID is registered over Bluetooth
/// (see CanonBluetooth) and must be the same bytes in the PTP/IP handshake.
nonisolated enum PTPIdentity {
    static var name: String { UserDefaults.standard.string(forKey: "ptpName") ?? "R8Film" }

    static var guid: Data {
        let defaults = UserDefaults.standard
        // A "-ptpGUID <hex>" launch argument overrides it (testing in the simulator).
        if let hex = defaults.string(forKey: "ptpGUID"), let data = data(hex: hex), data.count == 16 { return data }
        if let data = defaults.data(forKey: "ptpip.guid"), data.count == 16 { return data }
        let data = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        defaults.set(data, forKey: "ptpip.guid")
        return data
    }

    private static func data(hex: String) -> Data? {
        let digits = Array(hex.filter(\.isHexDigit))
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(digits[i...i + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return Data(bytes)
    }
}

nonisolated enum PTPError: LocalizedError {
    case noAnswer, rejected(UInt32), closed, timeout, response(UInt16, UInt16), malformed(String), notFound

    var errorDescription: String? {
        switch self {
        case .noAnswer:
            "The camera didn't answer. Check that it is waiting for a smartphone connection, and that this iPhone is paired with it over Bluetooth."
        case .rejected(let reason): "The camera refused the connection (reason \(String(format: "0x%X", reason)))."
        case .closed: "The connection to the camera was lost."
        case .timeout: "The camera stopped answering."
        case .response(let op, let code): String(format: "The camera answered 0x%04X to operation 0x%04X.", code, op)
        case .malformed(let what): "Unexpected data from the camera (\(what))."
        case .notFound: "That file is no longer listed on the camera."
        }
    }
}

// MARK: - Little-endian helpers

nonisolated enum LE {
    static func put<T: FixedWidthInteger>(_ value: T, _ data: inout Data) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    static func get<T: FixedWidthInteger>(_ data: Data, _ offset: Int) -> T {
        var v: T = 0
        let start = data.startIndex + offset
        _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: start..<start + MemoryLayout<T>.size) }
        return T(littleEndian: v)
    }

    /// PTP string: a count of UTF-16 units (null included), then the units.
    static func string(_ data: Data, _ offset: Int) -> String {
        let start = data.startIndex + offset
        guard start < data.endIndex else { return "" }
        let count = Int(data[start])
        let end = min(start + 1 + 2 * count, data.endIndex)
        let text = String(data: data[(start + 1)..<end], encoding: .utf16LittleEndian) ?? ""
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    }
}

// MARK: - Socket

/// One TCP channel speaking PTP/IP packets: [length u32][type u32][payload].
nonisolated final class PTPSocket: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "r8film.ptpip")

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    func open() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: PTPError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func close() { connection.cancel() }

    func send(type: UInt32, _ payload: Data = Data()) async throws {
        var packet = Data()
        LE.put(UInt32(payload.count + 8), &packet)
        LE.put(type, &packet)
        packet.append(payload)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func packet() async throws -> (type: UInt32, body: Data) {
        let header = try await receive(8)
        let length: UInt32 = LE.get(header, 0)
        let type: UInt32 = LE.get(header, 4)
        guard length >= 8, length < 64 << 20 else { throw PTPError.malformed("packet length \(length)") }
        return (type, length > 8 ? try await receive(Int(length) - 8) : Data())
    }

    private func receive(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: PTPError.closed)
                }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { body() }
        }
    }
}

/// Runs `body`, giving up after `seconds`: `onTimeout` must unblock it (e.g. close its socket).
nonisolated func withTimeout<T: Sendable>(_ seconds: Double, onTimeout: @escaping @Sendable () -> Void,
                                          _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            onTimeout()
            throw PTPError.timeout
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

// MARK: - Camera

/// Canon's smartphone connection (what Camera Connect uses): PTP/IP on port 15740.
/// The camera only answers a phone it knows, so the iPhone must first be paired over Bluetooth.
/// PTP allows one operation at a time, so every operation goes through `exclusive`.
actor PTPIPCamera: CameraBackend {
    static let port: UInt16 = 15740
    private static let pageSize = 50
    private static let chunk: UInt64 = 1 << 20

    private struct ObjectInfo {
        let name: String
        let format: UInt16
        let size: UInt64
        var isFolder: Bool { format == 0x3001 }
    }

    let host: String
    /// The GUID as sent in the handshake. On the camera's own Wi-Fi (Bluetooth handover) the R8
    /// expects the bytes reversed compared with the home-network connection.
    private let guid: Data
    /// Camera-network sessions set Canon's remote mode, as CPtpCamera::OpenSessionSelf does.
    private let remoteMode: Bool
    /// How long to keep retrying the first TCP connection (while iOS joins the camera's Wi-Fi).
    private let connectRetry: TimeInterval
    private var command: PTPSocket?
    private var events: PTPSocket?
    private var transactionID: UInt32 = 0
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var lastProgress = Date()
    private var background: [Task<Void, Never>] = []
    private var folders: [String: (storage: UInt32, handle: UInt32)] = [:]
    private var folderContents: [String: [UInt32]] = [:]
    private var objects: [String: (handle: UInt32, size: UInt64)] = [:]

    init(host: String, guid: Data = PTPIdentity.guid, remoteMode: Bool = false, connectRetry: TimeInterval = 0) {
        self.host = host
        self.guid = guid
        self.remoteMode = remoteMode
        self.connectRetry = connectRetry
    }

    /// "192.168.1.20", "192.168.1.20:15740" or "http://192.168.1.20/" → "192.168.1.20".
    nonisolated static func host(from input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = URLComponents(string: text.contains("://") ? text : "ptpip://" + text)?.host
        return host?.isEmpty == false ? host : nil
    }

    // MARK: Connection

    func open() async throws {
        let deadline = Date().addingTimeInterval(connectRetry)
        var command = PTPSocket(host: host, port: Self.port)
        while true {
            let attempt = command
            do {
                try await withTimeout(12, onTimeout: { attempt.close() }) { try await attempt.open() }
                break
            } catch {
                attempt.close()
                guard Date() < deadline else { throw error }
                try await Task.sleep(for: .seconds(1))
                command = PTPSocket(host: host, port: Self.port)
            }
        }
        let connected = command   // immutable copy for the closures below
        self.command = connected
        do {
            var hello = guid
            hello.append((PTPIdentity.name + "\0").data(using: .utf16LittleEndian)!)
            LE.put(UInt32(0x0001_0000), &hello)   // protocol version 1.0
            try await connected.send(type: 1, hello)   // InitCommandRequest
            // A camera that doesn't know this GUID stays silent instead of refusing.
            let ack = try await withTimeout(20, onTimeout: { connected.close() }) { try await connected.packet() }
            if ack.type == 5 { throw PTPError.rejected(ack.body.count >= 4 ? LE.get(ack.body, 0) : 0) }
            guard ack.type == 2, ack.body.count >= 4 else { throw PTPError.malformed("init ack \(ack.type)") }
            let connectionNumber: UInt32 = LE.get(ack.body, 0)

            let events = PTPSocket(host: host, port: Self.port)
            self.events = events
            try await withTimeout(10, onTimeout: { events.close() }) {
                try await events.open()
                var request = Data()
                LE.put(connectionNumber, &request)
                try await events.send(type: 3, request)   // InitEventRequest
                let reply = try await events.packet()
                guard reply.type == 4 else { throw PTPError.malformed("event ack \(reply.type)") }
            }
        } catch PTPError.timeout {
            shutdown()
            throw PTPError.noAnswer
        } catch {
            shutdown()
            throw error
        }

        // Session setup as Canon's SDK does it. The "remote mode" (0x9114) is refused by the R8 on
        // a home network; on its own Wi-Fi it is what Canon's app sends to complete the connection.
        let remoteMode = remoteMode
        try await exclusive {
            let (code, _) = try await transaction(0x1002, [1])   // OpenSession
            guard code == 0x2001 || code == 0x201E else { throw PTPError.response(0x1002, code) }
            _ = try? await transaction(0x1001)   // GetDeviceInfo
            _ = try? await transaction(0x9108)   // DeviceInfoEx
            if remoteMode {
                for mode: UInt32 in [0x15, 0x11] {
                    if (try? await transaction(0x9114, [mode]))?.0 == 0x2001 { break }
                }
            }
            if try await transaction(0x9115, [2]).0 != 0x2001 {   // SetEventMode
                _ = try await transaction(0x9115, [1])
            }
        }
        startBackgroundTasks()
        try await loadFolders()
    }

    func close() async {
        for task in background { task.cancel() }
        background = []
        guard command != nil else { return }
        // Close the session properly so the camera doesn't report a lost device.
        _ = try? await withTimeout(5, onTimeout: { [weak self] in Task { await self?.shutdown() } }) { [weak self] in
            try await self?.closeSession()
        }
        shutdown()
    }

    /// Asks the camera for its events with a short timeout. A connection that died while the app was
    /// suspended fails here, and is shut down.
    func isAlive() async -> Bool {
        guard command != nil else { return false }
        do {
            _ = try await withTimeout(4, onTimeout: { [weak self] in Task { await self?.shutdown() } }) { [weak self] in
                guard let self else { throw PTPError.closed }
                return try await self.poll()
            }
            return command != nil
        } catch {
            shutdown()
            return false
        }
    }

    private func poll() async throws -> UInt16 {
        try await exclusive { try await transaction(0x9116).0 }   // GetEvent
    }

    /// Canon's own close sequence (CPtpCamera::CloseSessionSelf).
    private func closeSession() async throws {
        _ = try await exclusive {
            _ = try? await transaction(0x9115, [0])             // SetEventMode off
            _ = try? await transaction(0x9114, [0])             // SetRemoteMode off
            return try await transaction(0x1003)                // CloseSession
        }
    }

    private func shutdown() {
        for task in background { task.cancel() }
        background = []
        command?.close()
        events?.close()
        command = nil
        events = nil
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    /// Keeps the camera's event channel drained, answers its liveness probes, polls events while
    /// idle (as Camera Connect does) and drops the connection if an operation stalls.
    private func startBackgroundTasks() {
        if let events {
            background.append(Task.detached {
                while !Task.isCancelled {
                    guard let packet = try? await events.packet() else { break }
                    if packet.type == 13 { try? await events.send(type: 14) }   // ProbeRequest → ProbeResponse
                }
            })
        }
        background.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                await self.tick()
            }
        })
    }

    private func tick() async {
        if busy {
            if Date().timeIntervalSince(lastProgress) > 30 { shutdown() }
            return
        }
        _ = try? await exclusive { try await transaction(0x9116) }   // GetEvent
    }

    // MARK: Operations

    private func exclusive<T>(_ body: () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
        guard command != nil else { throw PTPError.closed }
        try Task.checkCancellation()   // e.g. a thumbnail scrolled away while waiting
        return try await body()
    }

    /// Runs one operation (data coming from the camera, if any). Returns the response code and data.
    private func transaction(_ code: UInt16, _ params: [UInt32] = [],
                             into sink: ((Data) throws -> Void)? = nil) async throws -> (UInt16, Data) {
        guard let command else { throw PTPError.closed }
        transactionID &+= 1
        var request = Data()
        LE.put(UInt32(1), &request)   // data phase: none or camera → phone
        LE.put(code, &request)
        LE.put(transactionID, &request)
        for param in params { LE.put(param, &request) }
        lastProgress = Date()
        try await command.send(type: 6, request)   // OperationRequest
        var data = Data()
        while true {
            let packet = try await command.packet()
            lastProgress = Date()
            switch packet.type {
            case 9: continue   // StartData
            case 10, 12:   // Data, EndData
                let chunk = packet.body.dropFirst(4)
                if let sink { try sink(Data(chunk)) } else { data.append(chunk) }
            case 7:   // OperationResponse
                return (LE.get(packet.body, 0), data)
            default:
                throw PTPError.malformed("packet type \(packet.type)")
            }
        }
    }

    private func check(_ code: UInt16, _ params: [UInt32] = [], into sink: ((Data) throws -> Void)? = nil) async throws -> Data {
        let (response, data) = try await transaction(code, params, into: sink)
        guard response == 0x2001 else { throw PTPError.response(code, response) }
        return data
    }

    private func children(_ storage: UInt32, _ parent: UInt32) async throws -> [UInt32] {
        let data = try await check(0x1007, [storage, 0, parent])   // GetObjectHandles
        let count = Int(LE.get(data, 0) as UInt32)
        guard data.count >= 4 + 4 * count else { throw PTPError.malformed("handles") }
        return (0..<count).map { LE.get(data, 4 + 4 * $0) as UInt32 }
    }

    private func objectInfo(_ handle: UInt32) async throws -> ObjectInfo {
        let data = try await check(0x1008, [handle])   // GetObjectInfo
        guard data.count > 53 else { throw PTPError.malformed("object info") }
        return ObjectInfo(name: LE.string(data, 52), format: LE.get(data, 4), size: UInt64(LE.get(data, 8) as UInt32))
    }

    private func object(_ file: CameraFile) throws -> (handle: UInt32, size: UInt64) {
        guard let object = objects[file.path] else { throw PTPError.notFound }
        return object
    }

    // MARK: Browsing

    /// The folders inside DCIM on every card.
    private func loadFolders() async throws {
        try await exclusive {
            let ids = try await check(0x1004)   // GetStorageIDs
            let count = Int(LE.get(ids, 0) as UInt32)
            for i in 0..<count where ids.count >= 8 + 4 * i {
                let storage: UInt32 = LE.get(ids, 4 + 4 * i)
                for root in try await children(storage, 0xFFFF_FFFF) {
                    let info = try await objectInfo(root)
                    guard info.isFolder, info.name == "DCIM" else { continue }
                    for sub in try await children(storage, root) {
                        let folder = try await objectInfo(sub)
                        if folder.isFolder { folders["/DCIM/\(folder.name)"] = (storage, sub) }
                    }
                }
            }
        }
    }

    func directories() async throws -> [String] {
        folders.keys.sorted()
    }

    func pageCount(directory: String) async -> Int {
        guard let folder = folders[directory],
              let handles = try? await exclusive({ try await children(folder.storage, folder.handle) })
        else { return 1 }
        folderContents[directory] = handles.sorted()   // handles grow with each new picture
        return max(1, (handles.count + Self.pageSize - 1) / Self.pageSize)
    }

    func files(in directory: String, page: Int) async throws -> [CameraFile] {
        let all = folderContents[directory] ?? []
        let start = (page - 1) * Self.pageSize
        guard start >= 0, start < all.count else { return [] }
        let slice = all[start..<min(start + Self.pageSize, all.count)]
        return try await exclusive {
            var files: [CameraFile] = []
            for handle in slice {
                let info = try await objectInfo(handle)
                guard !info.isFolder else { continue }
                let path = "\(directory)/\(info.name)"
                objects[path] = (handle, info.size)
                files.append(CameraFile(path: path))
            }
            return files
        }
    }

    func thumbnail(_ file: CameraFile) async throws -> Data {
        let handle = try object(file).handle
        return try await exclusive { try await check(0x100A, [handle]) }   // GetThumb
    }

    func previewJPEG(_ file: CameraFile) async throws -> Data {
        let (handle, size) = try object(file)
        if file.ext == "cr3" {
            // The CR3's ~1620 px preview JPEG sits in its first few hundred KB.
            for limit: UInt64 in [512 << 10, 2 << 20] {
                let length = UInt32(min(limit, size))
                let head = try await exclusive { try await check(0x101B, [handle, 0, length]) }   // GetPartialObject
                if let jpeg = Self.cr3Preview(head) { return jpeg }
                if UInt64(length) >= size { break }
            }
            return try await thumbnail(file)
        }
        if file.isRAW { return try await thumbnail(file) }
        return try await exclusive { try await check(0x1009, [handle]) }   // GetObject: JPEG/HEIF, a few MB
    }

    /// The JPEG inside a CR3's PRVW box: its length (big-endian u32) sits right before it.
    nonisolated static func cr3Preview(_ data: Data) -> Data? {
        guard let tag = data.range(of: Data("PRVW".utf8)),
              let soi = data.range(of: Data([0xFF, 0xD8]), in: tag.upperBound..<data.endIndex),
              soi.lowerBound - 4 >= tag.upperBound else { return nil }
        let length = data[(soi.lowerBound - 4)..<soi.lowerBound].reduce(0) { $0 << 8 | Int($1) }
        guard length > 2, soi.lowerBound + length <= data.endIndex else { return nil }
        return data.subdata(in: soi.lowerBound..<soi.lowerBound + length)
    }

    func download(_ file: CameraFile, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let (handle, size) = try object(file)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var offset: UInt64 = 0
        try await exclusive {
            while offset < size {
                let length = UInt32(min(Self.chunk, size - offset))
                let data = try await check(0x101B, [handle, UInt32(truncatingIfNeeded: offset), length])
                guard !data.isEmpty else { throw PTPError.malformed("empty read") }
                try output.write(contentsOf: data)
                offset += UInt64(data.count)
                progress(Double(offset) / Double(max(size, 1)))
            }
            _ = try? await transaction(0x9117, [handle])   // TransferComplete
        }
        return url
    }
}
