import CoreBluetooth
import Observation

/// The Bluetooth side of Canon's smartphone connection.
///
/// Pairing registers this iPhone's PTP/IP GUID and name with the camera once; after that the camera
/// accepts the iPhone's PTP/IP connections over Wi-Fi. While connected over Wi-Fi the app also keeps
/// the Bluetooth link up, as Camera Connect does, so the camera doesn't report a lost device.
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

    private enum Mode { case none, pair, link }

    private static func canon(_ short: String) -> CBUUID { CBUUID(string: "\(short)-0000-1000-0000-d8492fffa821") }
    private static let sessionService = canon("00010000")
    private static let sessionControl = canon("0001000a")
    private static let pairingControl = canon("00010006")
    private static let sessionStatus = canon("0001000c")
    /// Bluetooth SIG company identifier of Canon Inc., little-endian in advertisements.
    private static let canonCompany: [UInt8] = [0xA9, 0x01]

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var mode = Mode.none
    @ObservationIgnored private var discoveredName: String?
    @ObservationIgnored private var writes: [(CBCharacteristic, Data)] = []
    @ObservationIgnored private var timeout: Task<Void, Never>?

    // MARK: Public

    /// Registers this iPhone with a camera that is in Bluetooth pairing mode.
    func pair() {
        disconnectPeripheral()
        mode = .pair
        state = .searching
        discoveredName = nil
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled, self.mode == .pair else { return }
            self.fail("No camera finished pairing. On the camera, open Bluetooth pairing for a smartphone and try again.")
        }
        startCentral()
    }

    /// Connects to the paired camera and stays connected until `release()`.
    func stayConnected() {
        guard pairedCamera != nil, mode == .none else { return }
        mode = .link
        startCentral()
    }

    func release() {
        guard mode == .link else { return }
        mode = .none
        disconnectPeripheral()
    }

    // MARK: Private

    private func startCentral() {
        if let central {
            if central.state == .poweredOn { centralReady(central) }
        } else {
            central = CBCentralManager(delegate: self, queue: .main)   // ready → centralReady
        }
    }

    private func centralReady(_ central: CBCentralManager) {
        switch mode {
        case .pair:
            central.scanForPeripherals(withServices: nil)
        case .link:
            guard let text = UserDefaults.standard.string(forKey: Keys.peripheral), let id = UUID(uuidString: text),
                  let known = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
            peripheral = known
            known.delegate = self
            central.connect(known)   // pending until the camera is in range: no timeout
        case .none:
            break
        }
    }

    private func disconnectPeripheral() {
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        writes = []
    }

    private func fail(_ message: String) {
        timeout?.cancel()
        mode = .none
        disconnectPeripheral()
        state = .failed(message)
    }

    private func paired() {
        timeout?.cancel()
        let name = discoveredName ?? peripheral?.name ?? "Canon camera"
        UserDefaults.standard.set(peripheral?.identifier.uuidString, forKey: Keys.peripheral)
        UserDefaults.standard.set(name, forKey: Keys.name)
        pairedCamera = name
        state = .idle
        mode = .link   // stay connected, like Camera Connect
    }

    private func writeNext() {
        guard let peripheral, !writes.isEmpty else { return }
        let (characteristic, data) = writes.removeFirst()
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }

    private func handleCharacteristics(of service: CBService) {
        guard let peripheral, let characteristics = service.characteristics else { return }
        func find(_ uuid: CBUUID) -> CBCharacteristic? { characteristics.first { $0.uuid == uuid } }
        if let status = find(Self.sessionStatus) { peripheral.setNotifyValue(true, for: status) }
        guard mode == .pair else { return }
        guard let control = find(Self.sessionControl), let pairing = find(Self.pairingControl) else {
            fail("This camera doesn't offer Canon's smartphone pairing.")
            return
        }
        peripheral.setNotifyValue(true, for: pairing)   // the camera answers there
        let name = Data(PTPIdentity.name.utf8)
        writes = [
            (control, Data([0x03]) + PTPIdentity.guid),   // the GUID used later for PTP/IP
            (control, Data([0x04]) + name),               // nickname shown on the camera
            (control, Data([0x05, 0x01])),                // device type: iOS
            (pairing, Data([0x01]) + name),               // pairing request
        ]
        writeNext()
    }
}

// MARK: - CoreBluetooth delegates (called on the main queue)

extension CanonBluetooth: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn: centralReady(central)
            case .unauthorized where mode == .pair: fail("R8Film isn't allowed to use Bluetooth. Turn it on in Settings › R8Film.")
            case .poweredOff where mode == .pair: fail("Turn Bluetooth on to pair with the camera.")
            case .unsupported where mode == .pair: fail("Bluetooth isn't available on this device.")
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let maker = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              Array(maker.prefix(2)) == CanonBluetooth.canonCompany else { return }
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        MainActor.assumeIsolated {
            guard mode == .pair, self.peripheral == nil else { return }
            central.stopScan()
            self.peripheral = peripheral
            discoveredName = name ?? peripheral.name
            peripheral.delegate = self
            state = .pairing
            central.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            peripheral.discoverServices([Self.sessionService])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            if mode == .pair { fail(error?.localizedDescription ?? "Couldn't connect to the camera.") }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard peripheral === self.peripheral else { return }   // an old link we closed ourselves
            switch mode {
            case .pair: fail("The camera ended the Bluetooth connection before pairing finished.")
            case .link: central.connect(peripheral)   // reconnect when it comes back
            case .none: break
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.sessionService }) else {
                if mode == .pair { fail("This camera doesn't offer Canon's smartphone pairing.") }
                return
            }
            peripheral.discoverCharacteristics([Self.sessionControl, Self.pairingControl, Self.sessionStatus], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated { handleCharacteristics(of: service) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard mode == .pair else { return }
            if let error { fail(error.localizedDescription) } else { writeNext() }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let value = characteristic.value ?? Data()
        let uuid = characteristic.uuid
        MainActor.assumeIsolated {
            guard mode == .pair, uuid == Self.pairingControl, let answer = value.first else { return }
            switch answer {
            case 0x02: paired()
            case 0x03: fail("The camera refused the pairing.")
            default: break
            }
        }
    }
}
