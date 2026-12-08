import CoreBluetooth
import Foundation
import Observation

/// The camera's own Wi-Fi network, as announced over Bluetooth.
struct CameraWifi: Sendable {
    let ssid: String
    let passphrase: String
    /// The camera's address on that network (192.168.1.2 on the R8).
    let address: String
}

/// The Bluetooth side of Canon's smartphone connection.
///
/// Pairing registers this iPhone's PTP/IP GUID and name with the camera once. After that the app can
/// ask the camera over Bluetooth to start its own Wi-Fi network ("handover", as Camera Connect does),
/// read that network's name and password, and stop it again when done.
@MainActor @Observable
final class CanonBluetooth: NSObject {
    enum State: Equatable {
        case idle, searching, pairing, failed(String)
    }

    static let shared = CanonBluetooth()

    private(set) var state: State = .idle
    /// Name of the camera this iPhone is paired with, if any.
    private(set) var pairedCamera: String? = UserDefaults.standard.string(forKey: Keys.name)

    private enum Keys {
        static let peripheral = "ble.cameraID"
        static let name = "ble.cameraName"
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func canon(_ short: String) -> CBUUID { CBUUID(string: "\(short)-0000-1000-0000-d8492fffa821") }
    private static let sessionService = canon("00010000")
    private static let sessionControl = canon("0001000a")   // SS_CP
    private static let pairingControl = canon("00010006")   // SS_PAIRED_CP
    private static let sessionStatus = canon("0001000c")
    private static let wifiService = canon("00020000")
    private static let wifiControl = canon("00020002")      // WAP_CP
    private static let wifiStatus = canon("00020003")
    private static let wifiSSID = canon("00020004")
    private static let wifiKey = canon("00020006")
    /// Bluetooth SIG company identifier of Canon Inc., little-endian in advertisements.
    nonisolated private static let canonCompany: [UInt8] = [0xA9, 0x01]

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var discoveredName: String?
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var connected = false
    @ObservationIgnored private var characteristics: [CBUUID: CBCharacteristic] = [:]
    @ObservationIgnored private var pendingServices = 0
    @ObservationIgnored private var writeResult: Result<Void, Error>?
    @ObservationIgnored private var values: [CBUUID: Data] = [:]
    @ObservationIgnored private var notifications: [(uuid: CBUUID, value: Data)] = []
    @ObservationIgnored private var linkError: String?
    @ObservationIgnored private var pairing: Task<Void, Never>?
    /// The camera's Wi-Fi was started by us and should be stopped on disconnect.
    @ObservationIgnored private var wifiStarted = false

    // MARK: Public

    /// Registers this iPhone with a camera that is in Bluetooth pairing mode.
    func pair() {
        pairing?.cancel()
        disconnectPeripheral()
        pairing = Task {
            do {
                try await runPairing()
                state = .idle
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
                disconnectPeripheral()
            }
        }
    }

    /// Asks the paired camera to start its Wi-Fi network and returns how to join it.
    func startWifi() async throws -> CameraWifi {
        guard pairedCamera != nil else { throw Failure(message: "Pair the camera over Bluetooth first.") }
        if !connected || characteristics[Self.wifiControl] == nil {
            disconnectPeripheral()
            try await connectPaired()
        }
        let address = try await finishSession()
        guard let control = characteristics[Self.wifiControl] else {
            throw Failure(message: "This camera can't start its Wi-Fi over Bluetooth.")
        }
        let mark = notifications.count
        try await write(Data([0x01]), to: control)   // WAP_CP START
        wifiStarted = true
        // Status indications: 01 xx while starting, 02 xx once the network is up.
        _ = try? await notification(from: Self.wifiStatus, after: mark, seconds: 20) { $0.first == 0x02 }
        guard let ssid = text(try await read(Self.wifiSSID)), !ssid.isEmpty,
              let key = text(try await read(Self.wifiKey)) else {
            throw Failure(message: "The camera didn't start its Wi-Fi. Check that Wi-Fi is enabled in its menu.")
        }
        return CameraWifi(ssid: ssid, passphrase: key, address: address ?? "192.168.1.2")
    }

    /// Stops the camera's Wi-Fi (if we started it) and drops the Bluetooth link.
    func stopWifi() {
        if wifiStarted, connected, let control = characteristics[Self.wifiControl] {
            peripheral?.writeValue(Data([0x02]), for: control, type: .withResponse)   // WAP_CP STOP
        }
        wifiStarted = false
        let link = peripheral
        Task {   // give the STOP write a moment before hanging up
            try? await Task.sleep(for: .seconds(1))
            if self.peripheral === link, !self.wifiStarted { self.disconnectPeripheral() }
        }
    }

    // MARK: Sequences

    private func runPairing() async throws {
        state = .searching
        discoveredName = nil
        let central = try await readyCentral()
        scanning = true
        central.scanForPeripherals(withServices: nil)
        let found = try await waitFor(60, "No camera found. On the camera, open Bluetooth pairing for a smartphone and try again.") {
            self.peripheral
        }
        state = .pairing
        try await connect(found)
        guard let pairingControl = characteristics[Self.pairingControl] else {
            throw Failure(message: "This camera doesn't offer Canon's smartphone pairing.")
        }
        try await writeIdentity()
        let mark = notifications.count
        try await write(Data([0x01]) + Data(PTPIdentity.name.utf8), to: pairingControl)   // pairing request
        let answer = try await notification(from: Self.pairingControl, after: mark, seconds: 60) { _ in true }
        guard answer.first == 0x02 else { throw Failure(message: "The camera refused the pairing.") }

        let name = discoveredName ?? found.name ?? "Canon camera"
        UserDefaults.standard.set(found.identifier.uuidString, forKey: Keys.peripheral)
        UserDefaults.standard.set(name, forKey: Keys.name)
        pairedCamera = name
        _ = try? await finishSession()   // the camera waits for this before it lists the phone
    }

    /// GUID, nickname and device type on SS_CP: sent when pairing and on every new session.
    private func writeIdentity() async throws {
        guard let control = characteristics[Self.sessionControl] else {
            throw Failure(message: "This camera doesn't offer Canon's smartphone connection.")
        }
        try await write(Data([0x03]) + PTPIdentity.guid, to: control)   // the GUID used for PTP/IP
        try await write(Data([0x04]) + Data(PTPIdentity.name.utf8), to: control)   // nickname shown on the camera
        try await write(Data([0x05, 0x01]), to: control)   // device type: iOS
    }

    /// Canon's initializeSequence: identity, Wi-Fi info request (0A), then SUCCESS (01) on SS_CP.
    /// Returns the camera's address on its own network, from the Wi-Fi info reply.
    private func finishSession() async throws -> String? {
        try await writeIdentity()
        var address: String?
        if let control = characteristics[Self.wifiControl] {
            let mark = notifications.count
            try await write(Data([0x0A]), to: control)   // WAP_CP REQUEST_AP_CONFIG
            if let reply = try? await notification(from: Self.wifiControl, after: mark, seconds: 5, { _ in true }) {
                address = Self.address(inWifiInfo: reply)
            }
        }
        if let control = characteristics[Self.sessionControl] {
            try await write(Data([0x01]), to: control)   // SS_CP SUCCESS
        }
        try await Task.sleep(for: .seconds(1))
        return address
    }

    /// The reply is 7F <len> then TLVs: 10 = IPv4 address (bytes reversed), 02 = BSSID, 30 = wait time.
    nonisolated static func address(inWifiInfo data: Data) -> String? {
        let bytes = Array(data)
        var i = 2
        while i + 2 <= bytes.count {
            let type = bytes[i], length = Int(bytes[i + 1])
            guard i + 2 + length <= bytes.count else { break }
            if type == 0x10, length == 4 {
                return bytes[(i + 2)..<(i + 6)].reversed().map(String.init).joined(separator: ".")
            }
            i += 2 + length
        }
        return nil
    }

    private func text(_ data: Data) -> String? {
        let trimmed = data.prefix { $0 != 0 }
        return String(data: trimmed, encoding: .utf8)
    }

    // MARK: Bluetooth steps

    private func readyCentral() async throws -> CBCentralManager {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        let central = central!
        try await waitFor(10, "Bluetooth isn't available.") { () -> Bool? in
            switch central.state {
            case .poweredOn: return true
            case .unauthorized: throw Failure(message: "R8Film isn't allowed to use Bluetooth. Turn it on in Settings › R8Film.")
            case .poweredOff: throw Failure(message: "Turn Bluetooth on to reach the camera.")
            case .unsupported: throw Failure(message: "Bluetooth isn't available on this device.")
            default: return nil
            }
        }
        return central
    }

    private func connectPaired() async throws {
        let central = try await readyCentral()
        guard let text = UserDefaults.standard.string(forKey: Keys.peripheral), let id = UUID(uuidString: text),
              let known = central.retrievePeripherals(withIdentifiers: [id]).first else {
            throw Failure(message: "The paired camera is unknown to this iPhone. Pair it again.")
        }
        try await connect(known)
    }

    private func connect(_ target: CBPeripheral) async throws {
        guard let central else { return }
        peripheral = target
        target.delegate = self
        connected = false
        linkError = nil
        characteristics = [:]
        pendingServices = -1
        central.connect(target)
        do {
            try await waitFor(20, "The camera didn't answer over Bluetooth. Turn it on and keep it close.") { () -> Bool? in
                if let error = self.linkError { throw Failure(message: error) }
                return self.connected && self.pendingServices == 0 ? true : nil
            }
        } catch {
            central.cancelPeripheralConnection(target)
            throw error
        }
        for uuid in [Self.sessionStatus, Self.pairingControl, Self.wifiStatus, Self.wifiControl] {
            if let characteristic = characteristics[uuid] { target.setNotifyValue(true, for: characteristic) }
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    private func write(_ data: Data, to characteristic: CBCharacteristic) async throws {
        guard let peripheral, connected else { throw Failure(message: "The Bluetooth link to the camera was lost.") }
        writeResult = nil
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
        try await waitFor(10, "The camera didn't confirm a Bluetooth write.") { () -> Bool? in
            guard let result = self.writeResult else { return nil }
            try result.get()
            return true
        }
    }

    private func read(_ uuid: CBUUID) async throws -> Data {
        guard let peripheral, let characteristic = characteristics[uuid] else {
            throw Failure(message: "The camera doesn't offer the expected Bluetooth data.")
        }
        values[uuid] = nil
        peripheral.readValue(for: characteristic)
        return try await waitFor(10, "The camera didn't answer a Bluetooth read.") { self.values[uuid] }
    }

    /// The first notification from `uuid` received after index `mark` that matches.
    private func notification(from uuid: CBUUID, after mark: Int, seconds: Double,
                              _ matches: @escaping (Data) -> Bool) async throws -> Data {
        try await waitFor(seconds, "The camera didn't answer over Bluetooth.") {
            self.notifications.dropFirst(mark).first { $0.uuid == uuid && matches($0.value) }?.value
        }
    }

    @discardableResult
    private func waitFor<T>(_ seconds: Double, _ message: String, _ check: () throws -> T?) async throws -> T {
        let end = Date().addingTimeInterval(seconds)
        while true {
            if let value = try check() { return value }
            guard Date() < end else { throw Failure(message: message) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func disconnectPeripheral() {
        if scanning { central?.stopScan(); scanning = false }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        connected = false
        characteristics = [:]
        notifications = []
        wifiStarted = false
    }
}

// MARK: - CoreBluetooth delegates (called on the main queue)

extension CanonBluetooth: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {}

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let maker = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              Array(maker.prefix(2)) == CanonBluetooth.canonCompany else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        MainActor.assumeIsolated {
            guard scanning, self.peripheral == nil else { return }
            central.stopScan()
            scanning = false
            self.peripheral = peripheral
            discoveredName = name ?? peripheral.name
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            connected = true
            peripheral.discoverServices([Self.sessionService, Self.wifiService])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }
            linkError = error?.localizedDescription ?? "Couldn't connect to the camera over Bluetooth."
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }   // an old link we closed ourselves
            connected = false
            linkError = "The camera ended the Bluetooth connection."
            writeResult = .failure(Failure(message: "The camera ended the Bluetooth connection."))
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            let services = peripheral.services ?? []
            pendingServices = services.count
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            for characteristic in service.characteristics ?? [] {
                characteristics[characteristic.uuid] = characteristic
            }
            pendingServices = max(0, pendingServices - 1)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            writeResult = error.map { .failure($0) } ?? .success(())
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let value = characteristic.value ?? Data()
        let uuid = characteristic.uuid
        let notifying = characteristic.isNotifying
        MainActor.assumeIsolated {
            values[uuid] = value
            if notifying { notifications.append((uuid, value)) }
        }
    }
}
