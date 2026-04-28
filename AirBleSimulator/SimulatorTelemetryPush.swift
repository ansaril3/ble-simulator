import Foundation

/// Publishes bluetooth.md §7 telemetry JSON to MQTT topic `airfryer/{device_id}/telemetry` so the API
/// (MQTT subscriber → `simulator_telemetry_snapshots`) and `GET /airfryer/device/status` stay in sync.
enum SimulatorTelemetryPush {
    /// Outcome of a telemetry publish (for in-app logging).
    struct TelemetryPublishResult: Sendable {
        let topic: String
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    struct PushError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct CookingPayload: Encodable {
        let device_id: String
        let timestamp: String
        let state: String
        let SKU: Int
        let recipe_name: String
        let temperature_actual: Int
        let temperature_target: Int
        let cooking_start_time: String
        let planned_end_time: String
        let wifi_signal_dbm: Int
        let errors: [String]
    }

    private struct IdlePayload: Encodable {
        let device_id: String
        let timestamp: String
        let state: String
        let SKU: Int
        let recipe_name: String
        let temperature_actual: Int
        let temperature_target: Int
        let cooking_start_time: String
        let planned_end_time: String
        let wifi_signal_dbm: Int
        let errors: [String]
    }

    private static func iso8601(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    private static func telemetryTopic(deviceId: String) -> String {
        "airfryer/\(deviceId)/telemetry"
    }

    /// Publishes MQTT QoS 1 telemetry with `state: cooking` (bluetooth.md §7).
    static func publishCooking(
        mqttHost: String,
        mqttPort: UInt16,
        mqttUsername: String?,
        mqttPassword: String?,
        deviceId: String,
        recipeName: String,
        currentTemp: Int,
        targetTemp: Int,
        cookingStart: Date,
        plannedEnd: Date
    ) async throws -> TelemetryPublishResult {
        let topic = telemetryTopic(deviceId: deviceId)
        let now = Date()
        let body = CookingPayload(
            device_id: deviceId,
            timestamp: iso8601(now),
            state: "cooking",
            SKU: 1_234_567_890,
            recipe_name: recipeName,
            temperature_actual: currentTemp,
            temperature_target: targetTemp,
            cooking_start_time: iso8601(cookingStart),
            planned_end_time: iso8601(plannedEnd),
            wifi_signal_dbm: -58,
            errors: []
        )
        let data = try encoder.encode(body)
        guard let json = String(data: data, encoding: .utf8) else {
            throw PushError(message: "Telemetry JSON encoding failed.")
        }
        try await SimulatorMqttTelemetryClient.publishJSON(
            host: mqttHost,
            port: mqttPort,
            username: mqttUsername,
            password: mqttPassword,
            topic: topic,
            jsonUTF8: json
        )
        return TelemetryPublishResult(topic: topic)
    }

    /// Publishes `state: idle` so the backend clears the telemetry snapshot override (same effect as legacy HTTP DELETE).
    static func publishIdleClear(
        mqttHost: String,
        mqttPort: UInt16,
        mqttUsername: String?,
        mqttPassword: String?,
        deviceId: String
    ) async throws -> TelemetryPublishResult {
        let topic = telemetryTopic(deviceId: deviceId)
        let now = Date()
        let body = IdlePayload(
            device_id: deviceId,
            timestamp: iso8601(now),
            state: "idle",
            SKU: 0,
            recipe_name: "",
            temperature_actual: 24,
            temperature_target: 180,
            cooking_start_time: iso8601(now),
            planned_end_time: iso8601(now),
            wifi_signal_dbm: -58,
            errors: []
        )
        let data = try encoder.encode(body)
        guard let json = String(data: data, encoding: .utf8) else {
            throw PushError(message: "Telemetry JSON encoding failed.")
        }
        try await SimulatorMqttTelemetryClient.publishJSON(
            host: mqttHost,
            port: mqttPort,
            username: mqttUsername,
            password: mqttPassword,
            topic: topic,
            jsonUTF8: json
        )
        return TelemetryPublishResult(topic: topic)
    }
}

// MARK: - OTA status (MQTT → cloud)

/// Publishes OTA progress to MQTT topic `airfryer/{device_id}/ota/status` consumed by the backend
/// OTA status subscriber (see backend `StartMQTTOtaStatusSubscriber`).
enum SimulatorOtaStatusPush {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    struct StatusPublishResult: Sendable {
        let topic: String
    }

    struct PushError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Payload: Encodable {
        let type: String
        let device_id: String
        let target_version: String
        let status: String
        let progress: Int
        let message: String?
    }

    private static func topic(deviceId: String) -> String {
        "airfryer/\(deviceId)/ota/status"
    }

    static func publish(
        mqttHost: String,
        mqttPort: UInt16,
        mqttUsername: String?,
        mqttPassword: String?,
        deviceId: String,
        targetVersion: String,
        status: String,
        progress: Int,
        message: String? = nil
    ) async throws -> StatusPublishResult {
        let t = topic(deviceId: deviceId)
        let body = Payload(
            type: "ota_status",
            device_id: deviceId,
            target_version: targetVersion,
            status: status,
            progress: max(0, min(100, progress)),
            message: message
        )
        let data = try encoder.encode(body)
        guard let json = String(data: data, encoding: .utf8) else {
            throw PushError(message: "OTA status JSON encoding failed.")
        }
        try await SimulatorMqttTelemetryClient.publishJSON(
            host: mqttHost,
            port: mqttPort,
            username: mqttUsername,
            password: mqttPassword,
            topic: t,
            jsonUTF8: json
        )
        return StatusPublishResult(topic: t)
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

// MARK: - Recipe by barcode (device scan → cloud; `bluetooth.md` §9.4)

/// `GET /airfryer/recipes/by-barcode/{code}` — public, no auth; same call as appliance firmware after reading a code.
enum SimulatorRecipeByBarcodeFetch {
    struct Response: Decodable {
        struct RecipeBody: Decodable {
            let temp: Int
            let timeSec: Int
            enum CodingKeys: String, CodingKey {
                case temp
                case timeSec = "time_sec"
            }
        }

        let recipeName: String
        let recipeBody: RecipeBody
        let version: String?

        enum CodingKeys: String, CodingKey {
            case recipeName = "recipe_name"
            case recipeBody = "recipe_body"
            case version
        }
    }

    enum FetchError: LocalizedError {
        case badBaseURL
        case emptyBarcode
        case badHTTP(Int, String)
        case notJSON

        var errorDescription: String? {
            switch self {
            case .badBaseURL:
                return "Set API base URL (same as firmware check / VV Air)."
            case .emptyBarcode:
                return "Enter a scanned code first."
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

    struct FetchResult: Sendable {
        let response: Response
        /// True when the recipe came from `SimulatorEmbeddedRecipeCatalog` (no HTTP).
        let usedEmbeddedTable: Bool
    }

    /// Resolves recipe: embedded firmware-style table first, then `GET /airfryer/recipes/by-barcode/{code}`.
    static func fetch(baseURL: String, barcode: String) async throws -> FetchResult {
        let trimmed = barcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FetchError.emptyBarcode }
        if let embedded = SimulatorEmbeddedRecipeCatalog.response(forLookupKey: trimmed) {
            return FetchResult(response: embedded, usedEmbeddedTable: true)
        }
        let cloud = try await fetchFromCloud(baseURL: baseURL, trimmedBarcode: trimmed)
        return FetchResult(response: cloud, usedEmbeddedTable: false)
    }

    private static func fetchFromCloud(baseURL: String, trimmedBarcode: String) async throws -> Response {
        guard let base = normalizedBase(baseURL) else {
            throw FetchError.badBaseURL
        }
        let enc = trimmedBarcode.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmedBarcode
        guard let url = URL(string: base + "/airfryer/recipes/by-barcode/" + enc) else {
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
