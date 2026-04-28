import CocoaMQTT
import Foundation

/// Listens to cloud command topic `airfryer/{device_id}/commands` and runs device-side actions (OTA over Wi‑Fi).
@MainActor
final class SimulatorMqttCommandListener: NSObject, ObservableObject {
    /// One cloud `cook_params_set` command (new `eventId` each message so SwiftUI can observe repeats).
    struct RemoteCookParams: Equatable {
        let eventId: UUID
        let cookName: String
        let targetTempC: Int
        let targetTimeSec: Int
    }

    enum ListenerError: LocalizedError {
        case invalidCommand
        case mqtt(String)
        var errorDescription: String? {
            switch self {
            case .invalidCommand: return "Invalid command payload."
            case let .mqtt(s): return "MQTT error: \(s)"
            }
        }
    }

    @Published private(set) var lastRemoteCookParams: RemoteCookParams?

    private var client: CocoaMQTT?
    private var currentTopic: String?
    private var deviceId: String = ""
    private var host: String = ""
    private var port: UInt16 = 1883
    private var username: String?
    private var password: String?

    var onLog: ((String) -> Void)?
    var onOtaStart: ((String) -> Void)? // targetVersion

    func start(
        host: String,
        port: UInt16,
        username: String?,
        password: String?,
        deviceId: String
    ) {
        stop()
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.username = username
        self.password = password
        self.deviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.host.isEmpty, !self.deviceId.isEmpty else { return }

        let clientID = "air-sim-cmd-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let mqtt = CocoaMQTT(clientID: String(clientID), host: self.host, port: self.port)
        mqtt.keepAlive = 60
        mqtt.cleanSession = true
        if let u = self.username, !u.isEmpty {
            mqtt.username = u
            mqtt.password = self.password
        }
        mqtt.delegate = self
        client = mqtt

        _ = mqtt.connect(timeout: 20)
        onLog?("MQTT commands: connecting to \(self.host):\(self.port) …")
    }

    func stop() {
        if let c = client {
            c.disconnect()
        }
        client = nil
        currentTopic = nil
    }

    private func subscribeCommands() {
        guard let mqtt = client, !deviceId.isEmpty else { return }
        let topic = "airfryer/\(deviceId)/commands"
        currentTopic = topic
        mqtt.subscribe(topic, qos: .qos1)
        onLog?("MQTT commands: subscribed \(topic)")
    }

    private func handleCommand(topic: String, payload: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = obj["type"] as? String
        else {
            onLog?("MQTT commands: invalid JSON payload.")
            return
        }
        switch type {
        case "cook_params_set":
            handleCookParamsSet(obj)
        case "ota_start":
            let target = (obj["target_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !target.isEmpty else {
                onLog?("MQTT commands: ota_start missing target_version")
                return
            }
            onLog?("MQTT commands: ota_start target=\(target)")
            onOtaStart?(target)
        default:
            onLog?("MQTT commands: ignoring type=\(type)")
        }
    }

    private func handleCookParamsSet(_ obj: [String: Any]) {
        let cookName = (obj["cook_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tempC = intField(obj["target_temp_c"])
        let timeSec = intField(obj["target_time_sec"])
        guard tempC > 0, timeSec > 0 else {
            onLog?("MQTT commands: cook_params_set missing or invalid target_temp_c / target_time_sec")
            return
        }
        let name = cookName.isEmpty ? "Custom cook" : cookName
        lastRemoteCookParams = RemoteCookParams(
            eventId: UUID(),
            cookName: name,
            targetTempC: tempC,
            targetTimeSec: timeSec
        )
        onLog?("MQTT commands: cook_params_set cook_name=\(name) target_temp_c=\(tempC) target_time_sec=\(timeSec)")
    }

    private func intField(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String, let i = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return i }
        return 0
    }
}

extension SimulatorMqttCommandListener: CocoaMQTTDelegate {
    nonisolated func mqtt(_ mqtt: CocoaMQTT, didConnectAck ack: CocoaMQTTConnAck) {
        Task { @MainActor in
            guard ack == .accept else {
                onLog?("MQTT commands: connect rejected (\(ack)).")
                return
            }
            onLog?("MQTT commands: connected.")
            subscribeCommands()
        }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didPublishMessage _: CocoaMQTTMessage, id _: UInt16) {}

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didPublishAck _: UInt16) {}

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didReceiveMessage message: CocoaMQTTMessage, id _: UInt16) {
        let payload = Data(message.payload)
        Task { @MainActor in
            self.handleCommand(topic: message.topic, payload: payload)
        }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didSubscribeTopics success: NSDictionary, failed _: [String]) {
        Task { @MainActor in
            onLog?("MQTT commands: subscribe ACK \(success.allKeys)")
        }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopics _: [String]) {}

    nonisolated func mqttDidPing(_ mqtt: CocoaMQTT) {}

    nonisolated func mqttDidReceivePong(_ mqtt: CocoaMQTT) {}

    nonisolated func mqttDidDisconnect(_ mqtt: CocoaMQTT, withError err: Error?) {
        Task { @MainActor in
            if let err {
                onLog?("MQTT commands: disconnected (\(err.localizedDescription)).")
            } else {
                onLog?("MQTT commands: disconnected.")
            }
        }
    }

    nonisolated func mqtt(_ mqtt: CocoaMQTT, didStateChangeTo state: CocoaMQTTConnState) {
        Task { @MainActor in
            onLog?("MQTT commands: state=\(state)")
        }
    }
}

