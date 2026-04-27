import Combine
import Foundation

/// In-memory state for VV-AF-01 pairing flow (`bluetooth.md` §2–4) including AES session key after ECDH.
final class AirFryerSimulatorState: ObservableObject {
    struct DeviceIdentity: Equatable {
        var deviceId: String
        var model: String
        var fwVersion: String
        var publicKeyId: String
    }

    @Published var identity: DeviceIdentity
    @Published var pairingMode: Bool
    var pairingExpiresAt: Date?
    private(set) var failedPairingAttempts: Int
    private(set) var authenticated: Bool
    private(set) var wifiConfigured: Bool
    private(set) var claimTokenReceived: Bool
    private(set) var currentNonce: String
    /// 32-byte AES key after successful `key_negotiation`; cleared on factory reset / new auth.
    private(set) var sessionKey: Data?

    init(
        identity: DeviceIdentity = .init(
            deviceId: "AFR-SIM001",
            model: "VV-AF-01",
            fwVersion: BleSimulatorDefaults.simulatedFirmwareVersion,
            publicKeyId: "pk-01"
        )
    ) {
        self.identity = identity
        self.pairingMode = true
        self.pairingExpiresAt = nil
        self.failedPairingAttempts = 0
        self.authenticated = false
        self.wifiConfigured = false
        self.claimTokenReceived = false
        self.currentNonce = AirFryerSimulatorState.makeNonce()
        self.sessionKey = nil
    }

    func beginPairingSession(duration: TimeInterval = 600) {
        pairingMode = true
        pairingExpiresAt = Date().addingTimeInterval(duration)
        rotateChallenge()
    }

    func pairingWindowExpired(now: Date = Date()) -> Bool {
        guard let end = pairingExpiresAt else { return false }
        return now >= end
    }

    func rotateChallenge() {
        currentNonce = Self.makeNonce()
    }

    func markAuthenticated() {
        authenticated = true
    }

    func setSessionKey(_ key: Data) {
        sessionKey = key
    }

    func clearSessionKey() {
        sessionKey = nil
    }

    func markWifiConfigured() {
        wifiConfigured = true
    }

    func markClaimReceived() {
        claimTokenReceived = true
    }

    func recordFailedPairing() {
        failedPairingAttempts += 1
    }

    func factoryReset() {
        pairingMode = true
        pairingExpiresAt = nil
        failedPairingAttempts = 0
        authenticated = false
        wifiConfigured = false
        claimTokenReceived = false
        sessionKey = nil
        rotateChallenge()
    }

    func manufacturerJSONData() throws -> Data {
        let obj: [String: Any] = [
            "device_id": identity.deviceId,
            "model": identity.model,
            "fw_version": identity.fwVersion,
            "public_key_id": identity.publicKeyId,
            "pairing_mode": pairingMode,
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    func challengeJSONData() throws -> Data {
        let obj: [String: Any] = [
            "type": "challenge",
            "device_id": identity.deviceId,
            "nonce": currentNonce,
            "public_key_id": identity.publicKeyId,
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }

    private static func makeNonce() -> String {
        let bytes = (0 ..< 8).map { _ in UInt8.random(in: 0 ... 255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
