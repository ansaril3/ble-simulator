import SwiftUI
import UIKit

struct ContentView: View {
    /// Cloud `POST …/simulator/telemetry` cadence while cooking (UI still updates every second).
    private static let cloudTelemetryIntervalSeconds = 10

    private static let telemetryLogISO: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    @StateObject private var ble = AirFryerBlePeripheralController()
    @AppStorage("sim_telemetry_base_url") private var simBaseURL: String = "https://airfryer.caligram.site"
    @AppStorage("sim_telemetry_secret") private var simSecret: String = "secret"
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
    /// Start of the active cooking session (after first successful cloud POST).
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
                        Text("Published on server")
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

                Section(header: Text("Advertising")) {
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
                        "In production, cooking status goes to the cloud via MQTT (bluetooth.md §7). While the backend has no MQTT ingestion, the simulator sends the same JSON to POST /airfryer/simulator/telemetry — then VV Air (polling /device/status) shows Cooking: Yes and temperatures."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    TextField("API base (no trailing /)", text: $simBaseURL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    SecureField("SIMULATOR_TELEMETRY_SECRET", text: $simSecret)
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
                    Text("Cooking status → cloud (VV Air test)")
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
            .navigationTitle("VV-AF-01 BLE")
            .onAppear {
                ble.logApplicationDidLaunch()
                ble.startBluetoothIfNeeded()
            }
            .task(id: simBaseURL) {
                await refreshPublishedFirmware()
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
            let http = try await SimulatorTelemetryPush.postCooking(
                baseURL: simBaseURL,
                simSecret: simSecret,
                deviceId: ble.state.identity.deviceId,
                recipeName: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end
            )
            logTelemetryPostSuccess(
                deviceId: ble.state.identity.deviceId,
                recipe: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end,
                http: http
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
                let http = try await SimulatorTelemetryPush.postCooking(
                    baseURL: simBaseURL,
                    simSecret: simSecret,
                    deviceId: ble.state.identity.deviceId,
                    recipeName: recipe,
                    currentTemp: simulatedCurrentTempC,
                    targetTemp: simTargetTempC,
                    cookingStart: start,
                    plannedEnd: end
                )
                cookingSessionStartedAt = start
                sessionElapsedSeconds = 0
                logTelemetryPostSuccess(
                    deviceId: ble.state.identity.deviceId,
                    recipe: recipe,
                    currentTemp: simulatedCurrentTempC,
                    targetTemp: simTargetTempC,
                    cookingStart: start,
                    plannedEnd: end,
                    http: http
                )
            } else {
                cookingSessionStartedAt = nil
                sessionElapsedSeconds = 0
                let http = try await SimulatorTelemetryPush.clearOverride(
                    baseURL: simBaseURL,
                    simSecret: simSecret,
                    deviceId: ble.state.identity.deviceId
                )
                logTelemetryDeleteSuccess(deviceId: ble.state.identity.deviceId, http: http)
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
            let http = try await SimulatorTelemetryPush.postCooking(
                baseURL: simBaseURL,
                simSecret: simSecret,
                deviceId: ble.state.identity.deviceId,
                recipeName: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end
            )
            logTelemetryPostSuccess(
                deviceId: ble.state.identity.deviceId,
                recipe: recipe,
                currentTemp: simulatedCurrentTempC,
                targetTemp: simTargetTempC,
                cookingStart: start,
                plannedEnd: end,
                http: http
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

    private func logTelemetryPostSuccess(
        deviceId: String,
        recipe: String,
        currentTemp: Int,
        targetTemp: Int,
        cookingStart: Date,
        plannedEnd: Date,
        http: SimulatorTelemetryPush.TelemetryHTTPResult
    ) {
        let esc = recipe.replacingOccurrences(of: "\"", with: "'")
        ble.appendLog(
            "telemetry POST device_id=\(deviceId) temp_act=\(currentTemp) temp_tgt=\(targetTemp) start=\(Self.telemetryLogISO.string(from: cookingStart)) end=\(Self.telemetryLogISO.string(from: plannedEnd)) recipe=\"\(esc)\" → HTTP \(http.statusCode) body: \(http.responseBody)"
        )
    }

    private func logTelemetryDeleteSuccess(deviceId: String, http: SimulatorTelemetryPush.TelemetryHTTPResult) {
        ble.appendLog("telemetry DELETE device_id=\(deviceId) → HTTP \(http.statusCode) body: \(http.responseBody)")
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
