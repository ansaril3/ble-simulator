import Combine
import Foundation

/// In-memory state for VV-AF-01 pairing flow (`bluetooth.md` §2–4). Crypto is not enforced (dev simulator).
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

    init(
        identity: DeviceIdentity = .init(
            deviceId: "AFR-SIM001",
            model: "VV-AF-01",
            fwVersion: "2.7.3",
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
