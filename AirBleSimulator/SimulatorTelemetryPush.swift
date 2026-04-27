import Foundation

/// Pushes a §7-style MQTT telemetry JSON to the backend so `GET /airfryer/device/status`
/// reflects an active cook (until MQTT ingestion exists; see air-backend + bluetooth.md §7).
enum SimulatorTelemetryPush {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    struct PushError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Payload: Encodable {
        let device_id: String
        let timestamp: String
        let state: String
        let SKU: Int
        let recipe_name: String
        let temperature_actual: Int
        let temperature_target: Int
        let cooking_start_time: String
        let planned_end_time: String
        let fan_speed: Int
        let wifi_signal_dbm: Int
        let errors: [String]
    }

    private static func iso8601(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    private static func normalizedBase(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.hasSuffix("/") ? String(t.dropLast()) : t
    }

    /// `POST /airfryer/simulator/telemetry` with body matching bluetooth.md §7.
    static func postCooking(
        baseURL: String,
        simSecret: String,
        deviceId: String,
        recipeName: String,
        currentTemp: Int,
        targetTemp: Int,
        durationSec: Int
    ) async throws {
        let base = try normalizedBaseString(baseURL)
        let now = Date()
        let end = now.addingTimeInterval(TimeInterval(durationSec))
        let body = Payload(
            device_id: deviceId,
            timestamp: iso8601(now),
            state: "cooking",
            SKU: 1234567890,
            recipe_name: recipeName,
            temperature_actual: currentTemp,
            temperature_target: targetTemp,
            cooking_start_time: iso8601(now),
            planned_end_time: iso8601(end),
            fan_speed: 3,
            wifi_signal_dbm: -58,
            errors: []
        )
        let data = try encoder.encode(body)
        try await request(base: base, path: "/airfryer/simulator/telemetry", method: "POST", body: data, simSecret: simSecret)
    }

    /// `DELETE /airfryer/simulator/telemetry?device_id=...` — removes override so status falls back to MVP defaults.
    static func clearOverride(baseURL: String, simSecret: String, deviceId: String) async throws {
        let base = try normalizedBaseString(baseURL)
        let enc = deviceId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? deviceId
        try await request(base: base, path: "/airfryer/simulator/telemetry?device_id=\(enc)", method: "DELETE", body: nil, simSecret: simSecret)
    }

    private static func normalizedBaseString(_ raw: String) throws -> String {
        guard let b = normalizedBase(raw) else {
            throw PushError(message: "Set API base URL (e.g. http://<your-mac>:8080 or production origin).")
        }
        return b
    }

    private static func request(base: String, path: String, method: String, body: Data?, simSecret: String) async throws {
        let t = simSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else {
            throw PushError(message: "Set simulator secret (matches SIMULATOR_TELEMETRY_SECRET on the server).")
        }
        guard let url = URL(string: base + path) else {
            throw PushError(message: "Invalid URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw PushError(message: "No HTTP response")
        }
        guard (200 ... 299).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8) ?? ""
            throw PushError(message: "HTTP \(http.statusCode) \(snippet)")
        }
    }
}

// MARK: - Published OTA metadata (same origin as VV Air `firmwareAvailable`)

/// `GET /airfryer/firmware/available` — public, no auth; matches `air-backend` + main app OTA UI.
enum SimulatorFirmwareAvailableFetch {
    struct Response: Decodable {
        let latestVersion: String
        let downloadURL: String?
        let sha256: String?
        enum CodingKeys: String, CodingKey {
            case latestVersion = "latest_version"
            case downloadURL = "download_url"
            case sha256 = "sha256"
        }
    }

    enum FetchError: LocalizedError {
        case badBaseURL
        case badHTTP(Int, String)
        case notJSON

        var errorDescription: String? {
            switch self {
            case .badBaseURL:
                return "Set API base URL (e.g. http://127.0.0.1:8080 or your deployed origin)."
            case let .badHTTP(code, snippet):
                return "HTTP \(code) \(snippet)"
            case .notJSON:
                return "Response was not valid JSON."
            }
        }
    }

    private static func normalizedBase(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.hasSuffix("/") ? String(t.dropLast()) : t
    }

    static func fetch(baseURL: String) async throws -> Response {
        guard let base = normalizedBase(baseURL) else {
            throw FetchError.badBaseURL
        }
        guard let url = URL(string: base + "/airfryer/firmware/available") else {
            throw FetchError.badBaseURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw FetchError.badHTTP(-1, "")
        }
        guard (200 ... 299).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8) ?? ""
            throw FetchError.badHTTP(http.statusCode, snippet)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw FetchError.notJSON
        }
    }
}
