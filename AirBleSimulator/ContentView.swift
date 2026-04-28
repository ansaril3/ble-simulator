import SwiftUI
import UIKit

struct ContentView: View {
    /// Cloud MQTT `airfryer/{device_id}/telemetry` cadence while cooking (UI still updates every second).
    private static let cloudTelemetryIntervalSeconds = 10

    private static let telemetryLogISO: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    @StateObject private var ble = AirFryerBlePeripheralController()
    @StateObject private var mqttCommands = SimulatorMqttCommandListener()
    @AppStorage("sim_telemetry_base_url") private var simBaseURL: String = BleSimulatorDefaults.telemetryApiBaseURL
    @AppStorage("sim_mqtt_host") private var simMqttHost: String = BleSimulatorDefaults.mqttBrokerHost
    @AppStorage("sim_mqtt_port") private var simMqttPort: String = BleSimulatorDefaults.mqttBrokerPort
    @AppStorage("sim_mqtt_username") private var simMqttUsername: String = BleSimulatorDefaults.mqttUsername
    @AppStorage("sim_mqtt_password") private var simMqttPassword: String = BleSimulatorDefaults.mqttPassword
    @State private var simCookingOn = false
    @State private var simRecipeName = "Chicken Wings"
    @State private var simDurationMin = 8
    @State private var simTargetTempC = 180
    /// Ramps 1 °C/s toward `simTargetTempC` while a cooking session is active (telemetry).
    @State private var simulatedCurrentTempC = 40
    @State private var simBusy = false
    @State private var simLastError: String?
    @State private var publishedLatestFirmware: String?
    @State private var publishedFirmwareError: String?
    @State private var publishedFirmwareBusy = false
    /// Simulates the on-appliance “scan packaging” flow (camera + cloud); enter the decoded payload here.
    @State private var packagedBarcodeInput = ""
    @State private var barcodeLookupBusy = false
    @State private var barcodeLookupError: String?
    /// Start of the active cooking session (after first successful MQTT publish).
    @State private var cookingSessionStartedAt: Date?
    /// Whole seconds elapsed in the session (for 10 s telemetry cadence). Reset when a session starts.
    @State private var sessionElapsedSeconds: Int = 0

    /// Drives the 1 Hz simulation loop; changes when a new session starts.
    private var cookingSessionLoopId: Double {
        guard simCookingOn, let s = cookingSessionStartedAt else { return -1 }
        return s.timeIntervalSince1970
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Device")) {
                    HStack {
                        Text("Model")
                        Spacer()
                        Text(ble.state.identity.model).foregroundStyle(.secondary)
                    }
                    if !ble.state.lastProvisionedWifiSsid.isEmpty {
                        HStack {
                            Text("Wi‑Fi SSID")
                            Spacer()
                            Text(ble.state.lastProvisionedWifiSsid)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(2)
                                .minimumScaleFactor(0.75)
                        }
                        HStack(alignment: .top) {
                            Text("Wi‑Fi password")
                            Spacer()
                            Text(ble.state.lastProvisionedWifiPassword.isEmpty ? "—" : ble.state.lastProvisionedWifiPassword)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(3)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    TextField("Device firmware (semver)", text: bindingFirmware)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    Text(
                        "Advertised on GATT AAF4 as fw_version — VV Air uses it as current_version for OTA. Default is below server latest until you run an update."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    HStack {
                        Text("Firmware on server")
                        Spacer()
                        if publishedFirmwareBusy {
                            ProgressView()
                        } else {
                            Text(publishedLatestFirmware ?? "—").foregroundStyle(.secondary)
                        }
                    }
                    Button("Refresh published firmware") {
                        Task { await refreshPublishedFirmware() }
                    }
                    .disabled(publishedFirmwareBusy)
                    if let publishedFirmwareError {
                        Text(publishedFirmwareError).font(.caption).foregroundStyle(.red)
                    }
                    TextField("device_id", text: bindingDeviceId)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Section(header: Text("Bluetooth advertising")) {
                    Button(ble.advertising ? "Stop advertising" : "Start advertising") {
                        ble.toggleAdvertising()
                    }
                    .disabled(!ble.bluetoothReady)
                    HStack {
                        Text("Bluetooth")
                        Spacer()
                        Text(ble.bluetoothReady ? "Ready" : "Unavailable")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text(
                        "On the real device the user points the built-in camera at the package. This app simulates firmware: it checks a small embedded barcode table first (no network for matching codes, e.g. 1); otherwise GET /airfryer/recipes/by-barcode/{code} on the same HTTP base as firmware check, then fills recipe name / target temp / duration below."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    TextField("Scanned code (barcode digits or QR payload)", text: $packagedBarcodeInput)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    Button("Simulate scan → resolve recipe") {
                        Task { await simulateDeviceBarcodeScan() }
                    }
                    .disabled(barcodeLookupBusy || packagedBarcodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if barcodeLookupBusy {
                        ProgressView()
                    }
                    if let barcodeLookupError {
                        Text(barcodeLookupError).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Scan barcode")
                }

                Section {
                    Text(
                        "Telemetry: MQTT QoS 1 to airfryer/{device_id}/telemetry (bluetooth.md §7). Broker host is the MQTT server (often same DNS as the API, not the https:// URL). The API uses MQTT_BROKER_URL in .env; VV Air uses GET /airfryer/device/status (polling)."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    TextField("HTTP API base (firmware check, no trailing /)", text: $simBaseURL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    TextField("MQTT broker host", text: $simMqttHost)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    TextField("MQTT broker port", text: $simMqttPort)
                        .keyboardType(.numberPad)
                        .autocorrectionDisabled()
                    TextField("MQTT username", text: $simMqttUsername)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    TextField("MQTT password", text: $simMqttPassword)
                    Stepper("Target temperature: \(simTargetTempC) °C", value: $simTargetTempC, in: 40 ... 250)
                        .onChange(of: simTargetTempC) { _ in
                            Task { await pushActiveCookingTelemetryIfNeeded() }
                        }
                    Stepper("Target cook time: \(simDurationMin) min", value: $simDurationMin, in: 1 ... 120)
                        .onChange(of: simDurationMin) { _ in
                            Task { await pushActiveCookingTelemetryIfNeeded() }
                        }
                    TextField("Recipe name", text: $simRecipeName)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Session")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Text("Temperature (current / target)")
                            Spacer()
                            if simCookingOn, cookingSessionStartedAt != nil {
                                Text("\(simulatedCurrentTempC) / \(simTargetTempC) °C")
                                    .monospacedDigit()
                                    .foregroundStyle(.primary)
                            } else {
                                Text("— / \(simTargetTempC) °C")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Text("Time (current / target)")
                            Spacer()
                            if simCookingOn, cookingSessionStartedAt != nil {
                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    let rem = remainingSeconds(at: context.date)
                                    Text("\(Self.mmss(rem)) / \(Self.mmss(simDurationMin * 60))")
                                        .monospacedDigit()
                                }
                            } else {
                                Text("— / \(Self.mmss(simDurationMin * 60))")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    Toggle("Start cooking", isOn: $simCookingOn)
                        .disabled(simBusy)
                        .onChange(of: simCookingOn) { on in
                            Task { await pushSimCookingState(enabled: on) }
                        }
                    if simBusy {
                        ProgressView()
                    }
                    if let simLastError {
                        Text(simLastError).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Cooking status and telemetry")
                }

                Section(header: Text("Reset")) {
                    Button("Factory reset", role: .destructive) {
                        ble.factoryReset()
                    }
                }

                Section {
                    ScrollView {
                        Text(ble.logLines.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 160, maxHeight: UIScreen.main.bounds.height * 0.5)
                } header: {
                    HStack {
                        Text("Log")
                        Spacer(minLength: 8)
                        Button {
                            copyLogToClipboard()
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                                .imageScale(.medium)
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Copy log to clipboard")
                    }
                }
            }
            .navigationTitle("Airfryer Simulator")
            .onAppear {
                ble.logApplicationDidLaunch()
                ble.startBluetoothIfNeeded()
            }
            .onDisappear {
                mqttCommands.stop()
            }
            .task(id: simBaseURL) {
                await refreshPublishedFirmware()
            }
            .onChange(of: mqttCommands.lastRemoteCookParams) { newValue in
                guard let p = newValue else { return }
                Task { await applyRemoteCookParamsFromCloud(p) }
            }
            .task(id: "\(simMqttHost)|\(simMqttPort)|\(simMqttUsername)|\(ble.state.identity.deviceId)") {
                mqttCommands.onLog = { [weak ble] line in
                    ble?.appendLog(line)
                }
                mqttCommands.onOtaStart = { [weak ble] target in
                    Task { @MainActor in
                        guard let ble else { return }
                        // Simulate a real Wi‑Fi OTA lifecycle by publishing incremental status.
                        let host = simMqttHost
                        let port = mqttPortValue()
                        let user = mqttUsernameOrNil()
                        let pass = mqttPasswordOrNil()
                        let devId = ble.state.identity.deviceId

                        do {
                            _ = try await SimulatorOtaStatusPush.publish(
                                mqttHost: host,
                                mqttPort: port,
                                mqttUsername: user,
                                mqttPassword: pass,
                                deviceId: devId,
                                targetVersion: target,
                                status: "downloading",
                                progress: 0
                            )
                            ble.appendLog("ota/status downloading 0%")
                            for p in stride(from: 10, through: 90, by: 20) {
                                try? await Task.sleep(nanoseconds: 700_000_000)
                                _ = try await SimulatorOtaStatusPush.publish(
                                    mqttHost: host,
                                    mqttPort: port,
                                    mqttUsername: user,
                                    mqttPassword: pass,
                                    deviceId: devId,
                                    targetVersion: target,
                                    status: "downloading",
                                    progress: p
                                )
                                ble.appendLog("ota/status downloading \(p)%")
                            }
                            try? await Task.sleep(nanoseconds: 700_000_000)
                            _ = try await SimulatorOtaStatusPush.publish(
                                mqttHost: host,
                                mqttPort: port,
                                mqttUsername: user,
                                mqttPassword: pass,
                                deviceId: devId,
                                targetVersion: target,
                                status: "applying",
                                progress: 95
                            )
                            ble.appendLog("ota/status applying")
                            try? await Task.sleep(nanoseconds: 900_000_000)

                            ble.applyFirmwareVersion(target)
                            _ = try await SimulatorOtaStatusPush.publish(
                                mqttHost: host,
                                mqttPort: port,
                                mqttUsername: user,
                                mqttPassword: pass,
                                deviceId: devId,
                                targetVersion: target,
                                status: "success",
                                progress: 100
                            )
                            ble.appendLog("ota/status success 100% (fw_version updated)")
                        } catch {
                            ble.appendLog("ota/status publish error: \(error.localizedDescription)")
                            _ = try? await SimulatorOtaStatusPush.publish(
                                mqttHost: host,
                                mqttPort: port,
                                mqttUsername: user,
                                mqttPassword: pass,
                                deviceId: devId,
                                targetVersion: target,
                                status: "failed",
                                progress: 0,
                                message: error.localizedDescription
                            )
                        }
                    }
                }
                mqttCommands.start(
                    host: simMqttHost,
                    port: mqttPortValue(),
                    username: mqttUsernameOrNil(),
                    password: mqttPasswordOrNil(),
                    deviceId: ble.state.identity.deviceId
                )
            }
            .task(id: cookingSessionLoopId) {
                guard cookingSessionLoopId >= 0, simCookingOn else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard simCookingOn, cookingSessionStartedAt != nil else { break }
                    await tickCookingSimulation()
                }
            }
        }
    }

    private func plannedSessionEnd(from start: Date) -> Date {
        start.addingTimeInterval(TimeInterval(simDurationMin * 60))
    }

    private func remainingSeconds(at date: Date) -> Int {
        guard let start = cookingSessionStartedAt else { return 0 }
        let total = simDurationMin * 60
        return max(0, total - Int(date.timeIntervalSince(start)))
    }

    private static func mmss(_ totalSec: Int) -> String {
        let m = totalSec / 60
        let s = totalSec % 60
        return String(format: "%d:%02d", m, s)
    }

    private static func initialSimulatedTemp(target: Int) -> Int {
        let candidate = target - 50
        let v = max(40, candidate)
        return min(v, target - 1)
    }

    @MainActor
    private func applyRemoteCookParamsFromCloud(_ p: SimulatorMqttCommandListener.RemoteCookParams) async {
        if simCookingOn {
            await pushSimCookingState(enabled: false)
        }
        simRecipeName = p.cookName
        simTargetTempC = max(40, min(250, p.targetTempC))
        simDurationMin = max(1, min(120, (p.targetTimeSec + 59) / 60))
        ble.appendLog("Applied cook params from MQTT (Start cooking on simulator when ready).")
    }

    /// Same HTTP recipe lookup the appliance performs after a successful camera scan (`bluetooth.md` §9.4).
    @MainActor
    private func simulateDeviceBarcodeScan() async {
        let code = packagedBarcodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            barcodeLookupError = "Enter a scanned code."
            return
        }
        barcodeLookupBusy = true
        barcodeLookupError = nil
        defer { barcodeLookupBusy = false }
        do {
            let result = try await SimulatorRecipeByBarcodeFetch.fetch(baseURL: simBaseURL, barcode: code)
            let r = result.response
            simRecipeName = r.recipeName
            simTargetTempC = max(40, min(250, r.recipeBody.temp))
            simDurationMin = max(1, min(120, (r.recipeBody.timeSec + 59) / 60))
            let ver = r.version ?? "—"
            if result.usedEmbeddedTable {
                ble.appendLog(
                    "Embedded barcode table (no HTTP) code=\(code) → \(r.recipeName) \(r.recipeBody.temp)°C \(r.recipeBody.timeSec)s version=\(ver)"
                )
            } else {
                ble.appendLog(
                    "GET /airfryer/recipes/by-barcode/\(code) → \(r.recipeName) \(r.recipeBody.temp)°C \(r.recipeBody.timeSec)s version=\(ver)"
                )
            }
            if simCookingOn {
                await pushActiveCookingTelemetryIfNeeded()
            }
        } catch {
            barcodeLookupError = error.localizedDescription
            ble.appendLog("recipe/by-barcode error: \(error.localizedDescription)")
        }
    }

    private func refreshPublishedFirmware() async {
        publishedFirmwareBusy = true
        defer { publishedFirmwareBusy = false }
        publishedFirmwareError = nil
        do {
            let r = try await SimulatorFirmwareAvailableFetch.fetch(baseURL: simBaseURL)
            publishedLatestFirmware = r.latestVersion
            ble.appendLog("GET /airfryer/firmware/available → latest_version=\(r.latestVersion)")
        } catch {
            publishedLatestFirmware = nil
            publishedFirmwareError = error.localizedDescription
        }
    }

    @MainActor
    private func tickCookingSimulation() async {
        guard simCookingOn, let start = cookingSessionStartedAt else { return }
        let now = Date()
        if remainingSeconds(at: now) == 0 {
            simCookingOn = false
            return
        }
        if simulatedCurrentTempC < simTargetTempC {
            simulatedCurrentTempC += 1
        } else if simulatedCurrentTempC > simTargetTempC {
            simulatedCurrentTempC -= 1
        }
        sessionElapsedSeconds += 1
        guard sessionElapsedSeconds % Self.cloudTelemetryIntervalSeconds == 0 else { return }
        do {
            let end = plannedSessionEnd(from: start)
            let recipe = normalizedRecipeName()
            let pub = try await SimulatorTelemetryPush.publishCooking(
                mqttHost: simMqttHost,
                mqttPort: mqttPortValue(),
                mqttUsername: mqttUsernameOrNil(),
                mqttPassword: mqttPasswordOrNil(),
                deviceId: ble.state.identity.deviceId,
                recipeName: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end
            )
            logTelemetryMqttSuccess(
                deviceId: ble.state.identity.deviceId,
                recipe: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end,
                pub: pub
            )
        } catch {
            simLastError = error.localizedDescription
            ble.appendLog("simulator telemetry error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func pushSimCookingState(enabled: Bool) async {
        simLastError = nil
        simBusy = true
        defer { simBusy = false }
        do {
            if enabled {
                let start = Date()
                let end = plannedSessionEnd(from: start)
                simulatedCurrentTempC = Self.initialSimulatedTemp(target: simTargetTempC)
                let recipe = normalizedRecipeName()
                let pub = try await SimulatorTelemetryPush.publishCooking(
                    mqttHost: simMqttHost,
                    mqttPort: mqttPortValue(),
                    mqttUsername: mqttUsernameOrNil(),
                    mqttPassword: mqttPasswordOrNil(),
                    deviceId: ble.state.identity.deviceId,
                    recipeName: recipe,
                    currentTemp: simulatedCurrentTempC,
                    targetTemp: simTargetTempC,
                    cookingStart: start,
                    plannedEnd: end
                )
                cookingSessionStartedAt = start
                sessionElapsedSeconds = 0
                logTelemetryMqttSuccess(
                    deviceId: ble.state.identity.deviceId,
                    recipe: recipe,
                    currentTemp: simulatedCurrentTempC,
                    targetTemp: simTargetTempC,
                    cookingStart: start,
                    plannedEnd: end,
                    pub: pub
                )
            } else {
                cookingSessionStartedAt = nil
                sessionElapsedSeconds = 0
                let pub = try await SimulatorTelemetryPush.publishIdleClear(
                    mqttHost: simMqttHost,
                    mqttPort: mqttPortValue(),
                    mqttUsername: mqttUsernameOrNil(),
                    mqttPassword: mqttPasswordOrNil(),
                    deviceId: ble.state.identity.deviceId
                )
                logTelemetryIdleSuccess(deviceId: ble.state.identity.deviceId, pub: pub)
            }
        } catch {
            simLastError = error.localizedDescription
            if enabled {
                simCookingOn = false
                cookingSessionStartedAt = nil
                sessionElapsedSeconds = 0
            }
            ble.appendLog("simulator telemetry error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func pushActiveCookingTelemetryIfNeeded() async {
        guard simCookingOn, let start = cookingSessionStartedAt else { return }
        simLastError = nil
        simBusy = true
        defer { simBusy = false }
        do {
            let end = plannedSessionEnd(from: start)
            let recipe = normalizedRecipeName()
            let pub = try await SimulatorTelemetryPush.publishCooking(
                mqttHost: simMqttHost,
                mqttPort: mqttPortValue(),
                mqttUsername: mqttUsernameOrNil(),
                mqttPassword: mqttPasswordOrNil(),
                deviceId: ble.state.identity.deviceId,
                recipeName: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end
            )
            logTelemetryMqttSuccess(
                deviceId: ble.state.identity.deviceId,
                recipe: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end,
                pub: pub
            )
            if remainingSeconds(at: Date()) == 0 {
                simCookingOn = false
            }
        } catch {
            simLastError = error.localizedDescription
            ble.appendLog("simulator telemetry error: \(error.localizedDescription)")
        }
    }

    private func copyLogToClipboard() {
        UIPasteboard.general.string = ble.logLines.joined(separator: "\n")
    }

    private func normalizedRecipeName() -> String {
        let t = simRecipeName.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Test recipe" : t
    }

    private func mqttPortValue() -> UInt16 {
        UInt16(simMqttPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1883
    }

    private func mqttUsernameOrNil() -> String? {
        let u = simMqttUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        return u.isEmpty ? nil : u
    }

    private func mqttPasswordOrNil() -> String? {
        let p = simMqttPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    private func logTelemetryMqttSuccess(
        deviceId: String,
        recipe: String,
        currentTemp: Int,
        targetTemp: Int,
        cookingStart: Date,
        plannedEnd: Date,
        pub: SimulatorTelemetryPush.TelemetryPublishResult
    ) {
        let esc = recipe.replacingOccurrences(of: "\"", with: "'")
        ble.appendLog(
            "telemetry MQTT topic=\(pub.topic) device_id=\(deviceId) temp_act=\(currentTemp) temp_tgt=\(targetTemp) start=\(Self.telemetryLogISO.string(from: cookingStart)) end=\(Self.telemetryLogISO.string(from: plannedEnd)) recipe=\"\(esc)\""
        )
    }

    private func logTelemetryIdleSuccess(deviceId: String, pub: SimulatorTelemetryPush.TelemetryPublishResult) {
        ble.appendLog("telemetry MQTT idle topic=\(pub.topic) device_id=\(deviceId)")
    }

    private var bindingDeviceId: Binding<String> {
        Binding(
            get: { ble.state.identity.deviceId },
            set: { ble.applyIdentity(deviceId: $0) }
        )
    }

    private var bindingFirmware: Binding<String> {
        Binding(
            get: { ble.state.identity.fwVersion },
            set: { ble.applyFirmwareVersion($0) }
        )
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
