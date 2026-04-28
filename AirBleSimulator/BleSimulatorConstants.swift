import CoreBluetooth

/// Default semver advertised on GATT AAF4 (`fw_version`) before a simulated OTA completes.
/// Keep it **below** backend `GET /airfryer/firmware/available` → `latest_version` so OTA checks match production logic.
enum BleSimulatorDefaults {
    static let simulatedFirmwareVersion = "1.0.0"

    /// HTTPS API origin for firmware check (`GET /airfryer/firmware/available`) — same realm as VV Air `BASE_URL`.
    static let telemetryApiBaseURL = "https://airfryer.caligram.site"

    /// Plain MQTT host (no scheme). Match `MQTT_BROKER_URL` on the API host; not the same as `https://…` path.
    static let mqttBrokerHost = "airfryer.caligram.site"
    /// Plain TCP port unless you add TLS in code (8883 is common for MQTTS).
    static let mqttBrokerPort = "1883"
    /// Match `MQTT_USERNAME` / `MQTT_PASSWORD` in `air-backend/.env` when the broker requires auth.
    static let mqttUsername = "airfryer_..rewr13"
    static let mqttPassword = "airfryer..rewr13."
}

/// GATT layout for the **VV Air BLE device simulator** (VV-AF-01). Aligns with message types in
/// `air-backend/docs/bluetooth.md` §13. UUIDs are provisional until embedded assigns final values.
enum BleSimulatorUUIDs {
    /// Primary service for onboarding / pairing JSON channel.
    static let airFryerService = CBUUID(string: "0000AAF0-0000-1000-8000-00805F9B34FB")
    /// Device → app: challenge JSON (`type: challenge`). Readable; refreshed when pairing resets.
    static let challengeCharacteristic = CBUUID(string: "0000AAF1-0000-1000-8000-00805F9B34FB")
    /// App → device: `auth_response`, `wifi_config`, `claim_token` (plain JSON for simulator / MVP).
    static let appToDeviceCharacteristic = CBUUID(string: "0000AAF2-0000-1000-8000-00805F9B34FB")
    /// Device → app: `auth_result`, `wifi_status`, `claim_token_status` (notify).
    static let deviceToAppCharacteristic = CBUUID(string: "0000AAF3-0000-1000-8000-00805F9B34FB")
    /// Read-only: full Manufacturer Specific Data JSON from spec §2.2 (AD packet size cannot hold it).
    static let manufacturerSnapshotCharacteristic = CBUUID(string: "0000AAF4-0000-1000-8000-00805F9B34FB")
}
