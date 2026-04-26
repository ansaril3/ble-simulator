import SwiftUI

struct ContentView: View {
    @StateObject private var ble = AirFryerBlePeripheralController()

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("О приложении")) {
                    Text(
                        "Периферийный BLE недоступен в iOS Simulator — запускайте на физическом iPhone. Протокол: air-backend/docs/bluetooth.md."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                Section(header: Text("Устройство")) {
                    HStack {
                        Text("Модель")
                        Spacer()
                        Text(ble.state.identity.model).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Прошивка")
                        Spacer()
                        Text(ble.state.identity.fwVersion).foregroundStyle(.secondary)
                    }
                    TextField("device_id", text: bindingDeviceId)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Section(header: Text("Реклама")) {
                    Toggle("Режим pairing", isOn: $ble.state.pairingMode)
                    Button(ble.advertising ? "Остановить рекламу" : "Начать рекламу") {
                        ble.toggleAdvertising()
                    }
                    .disabled(!ble.bluetoothReady)
                    HStack {
                        Text("Статус BT")
                        Spacer()
                        Text(ble.bluetoothReady ? "Готов" : "Недоступен")
                            .foregroundStyle(.secondary)
                    }
                }

                Section(header: Text("GATT (симулятор)")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Сервис")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(BleSimulatorUUIDs.airFryerService.uuidString)
                            .font(.caption2)
                    }
                    Text("AAF1 challenge (read/notify) · AAF2 app→device (write) · AAF3 device→app (notify) · AAF4 manufacturer JSON (read)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section(header: Text("Сброс")) {
                    Button("Factory reset", role: .destructive) {
                        ble.factoryReset()
                    }
                }

                Section(header: Text("Лог")) {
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
