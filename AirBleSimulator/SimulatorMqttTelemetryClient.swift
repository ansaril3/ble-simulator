import CocoaMQTT
import Foundation

/// One-shot MQTT publish (QoS 1) for lab telemetry to `airfryer/{device_id}/telemetry` (bluetooth.md §7).
enum SimulatorMqttTelemetryClient {
    struct MqttFailure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private final class PublishBox: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private let continuation: CheckedContinuation<Void, Error>

        init(_ continuation: CheckedContinuation<Void, Error>) {
            self.continuation = continuation
        }

        func complete(_ result: Result<Void, Error>) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            switch result {
            case .success:
                continuation.resume()
            case let .failure(err):
                continuation.resume(throwing: err)
            }
        }
    }

    /// Publishes JSON string on `topic` with MQTT 3.1.1 QoS 1, then disconnects.
    static func publishJSON(
        host: String,
        port: UInt16,
        username: String?,
        password: String?,
        topic: String,
        jsonUTF8: String
    ) async throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw MqttFailure(reason: "MQTT host is empty.")
        }

        let clientID = "air-sim-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let client = CocoaMQTT(clientID: String(clientID), host: trimmedHost, port: port)

        if let u = username?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            client.username = u
            client.password = password
        }
        client.keepAlive = 60
        client.cleanSession = true

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = PublishBox(cont)

            var timeoutTask: Task<Void, Never>?
            timeoutTask = Task {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard !Task.isCancelled else { return }
                client.disconnect()
                box.complete(.failure(MqttFailure(reason: "MQTT operation timed out.")))
            }

            func cancelTimeout() {
                timeoutTask?.cancel()
                timeoutTask = nil
            }

            client.didConnectAck = { mqtt, ack in
                guard ack == .accept else {
                    cancelTimeout()
                    mqtt.disconnect()
                    let name = String(describing: ack)
                    box.complete(.failure(MqttFailure(reason: "MQTT connect rejected: \(name)")))
                    return
                }
                _ = mqtt.publish(topic, withString: jsonUTF8, qos: .qos1, retained: false)
            }

            client.didPublishAck = { mqtt, _ in
                cancelTimeout()
                mqtt.disconnect()
                box.complete(.success(()))
            }

            client.didDisconnect = { _, err in
                if let err {
                    cancelTimeout()
                    box.complete(.failure(err))
                }
            }

            guard client.connect(timeout: 20) else {
                cancelTimeout()
                box.complete(.failure(MqttFailure(reason: "MQTT connect() returned false.")))
                return
            }
        }
    }
}
