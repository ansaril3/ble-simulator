import SwiftUI

struct ContentView: View {
    @StateObject private var ble = AirFryerBlePeripheralController()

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
                    HStack {
                        Text("Firmware")
                        Spacer()
                        Text(ble.state.identity.fwVersion).foregroundStyle(.secondary)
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
        }
    }

    private var bindingDeviceId: Binding<String> {
        Binding(
            get: { ble.state.identity.deviceId },
            set: { ble.applyIdentity(deviceId: $0) }
        )
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
