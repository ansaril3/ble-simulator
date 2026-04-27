import SwiftUI

struct ContentView: View {
    @StateObject private var ble = AirFryerBlePeripheralController()
    @AppStorage("sim_telemetry_base_url") private var simBaseURL: String = "https://airfryer.caligram.site"
    @AppStorage("sim_telemetry_secret") private var simSecret: String = "secret"
    @State private var simCookingOn = false
    @State private var simRecipeName = "Chicken Wings"
    @State private var simDurationMin = 8
    @State private var simBusy = false
    @State private var simLastError: String?
    @State private var publishedLatestFirmware: String?
    @State private var publishedFirmwareError: String?
    @State private var publishedFirmwareBusy = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("About")) {
                    Text(
                        "Peripheral BLE is not available in the iOS Simulator — use a physical iPhone. Protocol: air-backend/docs/bluetooth.md."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                Section(header: Text("Device")) {
                    HStack {
                        Text("Model")
                        Spacer()
                        Text(ble.state.identity.model).foregroundStyle(.secondary)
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
                    Toggle("Pairing mode", isOn: $ble.state.pairingMode)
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

                Section(header: Text("GATT (simulator)")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Service")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(BleSimulatorUUIDs.airFryerService.uuidString)
                            .font(.caption2)
                    }
                    Text("AAF1 challenge (read/notify) · AAF2 app→device (write) · AAF3 device→app (notify) · AAF4 manufacturer JSON (read)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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
                    Stepper("Duration: \(simDurationMin) min", value: $simDurationMin, in: 1 ... 120)
                    TextField("Recipe name", text: $simRecipeName)
                    Toggle("Simulate active cooking", isOn: $simCookingOn)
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

                Section(header: Text("Log")) {
                    ScrollView {
                        Text(ble.logLines.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 160)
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
    private func pushSimCookingState(enabled: Bool) async {
        simLastError = nil
        simBusy = true
        defer { simBusy = false }
        do {
            if enabled {
                try await SimulatorTelemetryPush.postCooking(
                    baseURL: simBaseURL,
                    simSecret: simSecret,
                    deviceId: ble.state.identity.deviceId,
                    recipeName: simRecipeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Test recipe" : simRecipeName,
                    currentTemp: 165,
                    targetTemp: 180,
                    durationSec: simDurationMin * 60
                )
                ble.appendLog("simulator → cloud: state=cooking (§7) for device_id=\(ble.state.identity.deviceId)")
            } else {
                try await SimulatorTelemetryPush.clearOverride(
                    baseURL: simBaseURL,
                    simSecret: simSecret,
                    deviceId: ble.state.identity.deviceId
                )
                ble.appendLog("simulator → cloud: cleared telemetry override for \(ble.state.identity.deviceId)")
            }
        } catch {
            simLastError = error.localizedDescription
            if enabled {
                simCookingOn = false
            }
            ble.appendLog("simulator telemetry error: \(error.localizedDescription)")
        }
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
