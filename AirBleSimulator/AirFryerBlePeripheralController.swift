import Combine
import CoreBluetooth
import Foundation

@MainActor
final class AirFryerBlePeripheralController: NSObject, ObservableObject {
    @Published private(set) var bluetoothReady = false
    @Published private(set) var advertising = false
    @Published private(set) var logLines: [String] = []
    var state: AirFryerSimulatorState

    private var peripheralManager: CBPeripheralManager?
    private var stateSubscription: AnyCancellable?
    private var service: CBMutableService?
    private var challengeChar: CBMutableCharacteristic?
    private var appToDeviceChar: CBMutableCharacteristic?
    private var deviceToAppChar: CBMutableCharacteristic?
    private var mfgSnapshotChar: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var pairingTimer: Timer?

    override init() {
        let s = AirFryerSimulatorState()
        self.state = s
        super.init()
        stateSubscription = s.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func appendLog(_ s: String) {
        let line = "\(Self.logTime()) \(s)"
        logLines.append(line)
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }

    func startBluetoothIfNeeded() {
        guard peripheralManager == nil else { return }
        peripheralManager = CBPeripheralManager(delegate: self, queue: nil, options: [CBPeripheralManagerOptionShowPowerAlertKey: true])
    }

    func toggleAdvertising() {
        if advertising {
            stopAdvertising()
        } else {
            startAdvertising()
        }
    }

    func factoryReset() {
        stopAdvertising()
        state.factoryReset()
        state.beginPairingSession()
        appendLog("Factory reset: pairing mode, new challenge.")
        rebuildGATT()
    }

    func applyIdentity(deviceId: String) {
        state.identity.deviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        rebuildGATT()
        appendLog("device_id set to \(state.identity.deviceId)")
    }

    // MARK: - Private

    private func startAdvertising() {
        startBluetoothIfNeeded()
        guard let pm = peripheralManager, pm.state == .poweredOn else {
            appendLog("Bluetooth not powered on — use a physical iPhone.")
            return
        }
        state.beginPairingSession()
        rebuildGATT()
        schedulePairingExpiry()

        let localName = "\(state.identity.model)-\(state.identity.deviceId)"
        var ad: [String: Any] = [
            CBAdvertisementDataLocalNameKey: localName,
            CBAdvertisementDataServiceUUIDsKey: [BleSimulatorUUIDs.airFryerService],
        ]
        if let mfg = try? compactManufacturerData() {
            ad[CBAdvertisementDataManufacturerDataKey] = mfg
        }
        pm.startAdvertising(ad)
        advertising = true
        appendLog("Started advertising as \(localName).")
    }

    private func stopAdvertising() {
        pairingTimer?.invalidate()
        pairingTimer = nil
        peripheralManager?.stopAdvertising()
        advertising = false
        appendLog("Stopped advertising.")
    }

    /// Best-effort manufacturer block: company ID `0xFFFF` + short UTF-8 hint (full JSON on GATT `AAF4`).
    private func compactManufacturerData() throws -> Data {
        var d = Data([0xFF, 0xFF])
        let hint = "{\"id\":\"\(state.identity.deviceId)\",\"pm\":\(state.pairingMode ? "true" : "false")}"
        guard let bytes = hint.data(using: .utf8) else { throw NSError(domain: "ble", code: 0) }
        let maxPayload = 22
        d.append(bytes.prefix(maxPayload))
        return d
    }

    private func schedulePairingExpiry() {
        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.state.pairingWindowExpired() {
                    self.appendLog("Pairing window expired (10 min). Stopping advertising.")
                    self.stopAdvertising()
                }
            }
        }
    }

    private func rebuildGATT() {
        guard let pm = peripheralManager else { return }
        if let existing = service {
            pm.remove(existing)
        }

        let challenge = CBMutableCharacteristic(
            type: BleSimulatorUUIDs.challengeCharacteristic,
            properties: [.read, .notify],
            value: nil,
            permissions: [.readable]
        )
        let appToDev = CBMutableCharacteristic(
            type: BleSimulatorUUIDs.appToDeviceCharacteristic,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let devToApp = CBMutableCharacteristic(
            type: BleSimulatorUUIDs.deviceToAppCharacteristic,
            properties: [.notify],
            value: nil,
            permissions: []
        )
        let mfgSnap = CBMutableCharacteristic(
            type: BleSimulatorUUIDs.manufacturerSnapshotCharacteristic,
            properties: [.read],
            value: nil,
            permissions: [.readable]
        )

        let svc = CBMutableService(type: BleSimulatorUUIDs.airFryerService, primary: true)
        svc.characteristics = [challenge, appToDev, devToApp, mfgSnap]
        pm.add(svc)

        challengeChar = challenge
        appToDeviceChar = appToDev
        deviceToAppChar = devToApp
        mfgSnapshotChar = mfgSnap
        service = svc
    }

    private func notifySubscribers(_ data: Data) {
        guard let char = deviceToAppChar, let pm = peripheralManager else { return }
        let ok = pm.updateValue(data, for: char, onSubscribedCentrals: nil)
        if !ok {
            appendLog("Notify queue full; retry on next runloop.")
            DispatchQueue.main.async { [weak self] in
                _ = self?.peripheralManager?.updateValue(data, for: char, onSubscribedCentrals: nil)
            }
        }
    }

    private func handleAppPayload(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else {
            appendLog("Invalid JSON from central.")
            state.recordFailedPairing()
            return
        }

        switch type {
        case "auth_response":
            // Simulator does not verify RS256; real firmware would (`bluetooth.md` §2.2).
            state.markAuthenticated()
            let reply: [String: Any] = ["type": "auth_result", "status": "ok"]
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                notifySubscribers(out)
            }
            appendLog("auth_response → auth_result ok")

        case "wifi_config":
            let ssid = (obj["ssid"] as? String) ?? ""
            let country = (obj["country_code"] as? String) ?? ""
            state.markWifiConfigured()
            let reply: [String: Any] = [
                "type": "wifi_status",
                "state": "connected",
                "ip": "192.168.1.45",
                "wifi_signal_dbm": -58,
            ]
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                notifySubscribers(out)
            }
            appendLog("wifi_config ssid=\(ssid) country=\(country) → connected")

        case "claim_token":
            state.markClaimReceived()
            let reply: [String: Any] = ["type": "claim_token_status", "status": "received"]
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                notifySubscribers(out)
            }
            appendLog("claim_token → received")

        default:
            appendLog("Unknown type: \(type)")
        }
    }

    private static func logTime() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

extension AirFryerBlePeripheralController: CBPeripheralManagerDelegate {
    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        Task { @MainActor in
            switch peripheral.state {
            case .poweredOn:
                bluetoothReady = true
                appendLog("Bluetooth powered on.")
            case .unsupported, .unauthorized, .poweredOff:
                bluetoothReady = false
                advertising = false
                appendLog("Bluetooth unavailable: \(peripheral.state.rawValue).")
            default:
                break
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        Task { @MainActor in
            if let error {
                appendLog("addService error: \(error.localizedDescription)")
            }
        }
    }

    nonisolated func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        Task { @MainActor in
            if let error {
                appendLog("startAdvertising error: \(error.localizedDescription)")
                advertising = false
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        Task { @MainActor in
            let cid = request.characteristic.uuid
            if cid == BleSimulatorUUIDs.challengeCharacteristic {
                Self.respondRead(
                    peripheral,
                    request,
                    data: try? state.challengeJSONData()
                )
                return
            }
            if cid == BleSimulatorUUIDs.manufacturerSnapshotCharacteristic {
                Self.respondRead(
                    peripheral,
                    request,
                    data: try? state.manufacturerJSONData()
                )
                return
            }
            peripheral.respond(to: request, withResult: .requestNotSupported)
        }
    }

    private static func respondRead(_ peripheral: CBPeripheralManager, _ request: CBATTRequest, data: Data?) {
        guard let full = data else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        if request.offset > full.count {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = full.subdata(in: request.offset ..< full.count)
        peripheral.respond(to: request, withResult: .success)
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        Task { @MainActor in
            for r in requests {
                guard let data = r.value else {
                    peripheral.respond(to: r, withResult: .invalidAttributeValueLength)
                    continue
                }
                handleAppPayload(data)
                peripheral.respond(to: r, withResult: .success)
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        Task { @MainActor in
            subscribedCentrals.append(central)
            appendLog("Central subscribed to \(characteristic.uuid.uuidString).")
            if characteristic.uuid == BleSimulatorUUIDs.challengeCharacteristic,
               let ch = challengeChar,
               let data = try? state.challengeJSONData()
            {
                _ = peripheral.updateValue(data, for: ch, onSubscribedCentrals: [central])
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        Task { @MainActor in
            subscribedCentrals.removeAll { $0.identifier == central.identifier }
        }
    }

}
