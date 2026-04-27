import Combine
import CoreBluetooth
import CryptoKit
import Foundation
import os

private let simLogger = Logger(subsystem: "com.vv.air.bleSimulator", category: "ble")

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
        simLogger.info("\(line, privacy: .public)")
    }

    func startBluetoothIfNeeded() {
        guard peripheralManager == nil else { return }
        peripheralManager = CBPeripheralManager(delegate: self, queue: nil, options: [CBPeripheralManagerOptionShowPowerAlertKey: true])
    }

    /// Once when the UI appears: in-app log and system log (Console / Xcode).
    func logApplicationDidLaunch() {
        appendLog("Application started.")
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

    /// Semver reported on manufacturer snapshot (AAF4) and echoed after simulated `ota_start`; aligns with backend OTA metadata.
    func applyFirmwareVersion(_ raw: String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = t.isEmpty ? BleSimulatorDefaults.simulatedFirmwareVersion : t
        guard v != state.identity.fwVersion else { return }
        var id = state.identity
        id.fwVersion = v
        state.identity = id
        appendLog("fw_version set to \(state.identity.fwVersion) (GATT AAF4 / OTA current)")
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
        // iOS `CBPeripheralManager` does not allow arbitrary Manufacturer Data in the ADV packet
        // (hence the "not allowed" warning). Full spec JSON is served via GATT read `AAF4`.
        let ad: [String: Any] = [
            CBAdvertisementDataLocalNameKey: localName,
            CBAdvertisementDataServiceUUIDsKey: [BleSimulatorUUIDs.airFryerService],
        ]
        pm.startAdvertising(ad)
        advertising = true
        appendLog("Advertising: local name + service UUID only (iOS disallows mfg data in the packet). JSON §2.2 is on AAF4.")
        appendLog("Started advertising as \(localName).")
    }

    private func stopAdvertising() {
        pairingTimer?.invalidate()
        pairingTimer = nil
        peripheralManager?.stopAdvertising()
        advertising = false
        appendLog("Stopped advertising.")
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
            state.clearSessionKey()
            // Simulator does not verify RS256; real firmware would (`bluetooth.md` §2.2).
            state.markAuthenticated()
            let reply: [String: Any] = ["type": "auth_result", "status": "ok"]
            if let out = try? JSONSerialization.data(withJSONObject: reply) {
                notifySubscribers(out)
            }
            appendLog("auth_response → auth_result ok")

        case "key_negotiation":
            guard state.authenticated else {
                appendLog("key_negotiation rejected: not authenticated")
                return
            }
            guard let nonceApp = obj["nonce_app"] as? String,
                  let peerB64 = obj["ephemeral_public"] as? String
            else {
                appendLog("key_negotiation: missing fields")
                return
            }
            do {
                let peerPub = try AirFryerBleSessionCrypto.decodePublicKeyBase64(peerB64)
                let devPriv = P256.KeyAgreement.PrivateKey()
                let secret = try devPriv.sharedSecretFromKeyAgreement(with: peerPub)
                let key = AirFryerBleSessionCrypto.deriveSessionKey(
                    nonceDevice: state.currentNonce,
                    nonceApp: nonceApp,
                    sharedSecret: secret
                )
                state.setSessionKey(key)
                let replyObj: [String: Any] = [
                    "type": "key_negotiation_reply",
                    "ephemeral_public": AirFryerBleSessionCrypto.encodePublicKeyBase64(devPriv.publicKey),
                ]
                if let out = try? JSONSerialization.data(withJSONObject: replyObj, options: [.sortedKeys]) {
                    notifySubscribers(out)
                }
                appendLog("key_negotiation → session key derived")
            } catch {
                appendLog("key_negotiation error: \(error.localizedDescription)")
            }

        case "wifi_config":
            let inner: [String: Any]
            if let ivB64 = obj["iv_b64"] as? String, let ctB64 = obj["ct_b64"] as? String,
               let iv = Data(base64Encoded: ivB64), let ct = Data(base64Encoded: ctB64),
               let sk = state.sessionKey
            {
                do {
                    let plain = try AirFryerBleSessionCrypto.aesCTRDecrypt(key: sk, iv: iv, ciphertext: ct)
                    guard let o = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
                        throw NSError(domain: "wifi", code: 2, userInfo: [NSLocalizedDescriptionKey: "inner JSON"])
                    }
                    inner = o
                } catch {
                    let errReply: [String: Any] = [
                        "type": "wifi_status",
                        "state": "error",
                        "error_code": "decrypt_failed",
                    ]
                    if let out = try? JSONSerialization.data(withJSONObject: errReply) {
                        notifySubscribers(out)
                    }
                    appendLog("wifi_config decrypt failed: \(error.localizedDescription)")
                    return
                }
            } else if obj["ssid"] != nil {
                let errReply: [String: Any] = [
                    "type": "wifi_status",
                    "state": "error",
                    "error_code": "encryption_required",
                ]
                if let out = try? JSONSerialization.data(withJSONObject: errReply) {
                    notifySubscribers(out)
                }
                appendLog("wifi_config rejected: plaintext not allowed after pairing crypto")
                return
            } else {
                appendLog("wifi_config: invalid payload")
                return
            }

            let ssid = (inner["ssid"] as? String) ?? ""
            let password = (inner["password"] as? String) ?? ""
            let country = (inner["country_code"] as? String) ?? ""
            state.setLastProvisionedWifi(ssid: ssid, password: password)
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

        case "ota_start":
            guard state.wifiConfigured else {
                let errReply: [String: Any] = [
                    "type": "ota_status",
                    "state": "error",
                    "error_code": "wifi_required",
                ]
                if let out = try? JSONSerialization.data(withJSONObject: errReply) {
                    notifySubscribers(out)
                }
                appendLog("ota_start rejected: Wi‑Fi not configured (complete provisioning first).")
                return
            }
            let target = (obj["target_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !target.isEmpty else {
                let errReply: [String: Any] = [
                    "type": "ota_status",
                    "state": "error",
                    "error_code": "bad_request",
                ]
                if let out = try? JSONSerialization.data(withJSONObject: errReply) {
                    notifySubscribers(out)
                }
                appendLog("ota_start: missing target_version")
                return
            }
            let downloadURL = obj["download_url"] as? String
            let sha = obj["sha256"] as? String
            appendLog("ota_start target=\(target) download_url=\(downloadURL ?? "—") sha256=\(sha?.prefix(8) ?? "—")…")
            applyFirmwareVersion(target)
            let okReply: [String: Any] = [
                "type": "ota_status",
                "state": "completed",
                "fw_version": target,
            ]
            if let out = try? JSONSerialization.data(withJSONObject: okReply) {
                notifySubscribers(out)
            }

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
                simLogger.error("startAdvertising failed: \(String(describing: error), privacy: .public)")
                appendLog("startAdvertising error: \(error.localizedDescription)")
                advertising = false
            } else {
                simLogger.info("peripheralManagerDidStartAdvertising: OK")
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
