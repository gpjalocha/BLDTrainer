import SwiftUI
import CoreBluetooth
import Combine

struct ConnectView: View {
    @EnvironmentObject var bluetooth: BluetoothManager
    @State private var macEntryText: String = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                // Radio off / permission denied: say which, and how to fix it, in place of the
                // connection status (which can only ever read "Not Connected" then).
                if bluetooth.radioState.blocksScanning {
                    BluetoothRadioCard(state: bluetooth.radioState)
                        .padding(.horizontal)
                } else {
                    // Connection status card
                    StatusCard(state: bluetooth.connectionState)
                        .padding(.horizontal)
                }

                // Battery (when connected)
                if case .connected(_) = bluetooth.connectionState {
                    HStack {
                        Image(systemName: batteryIcon(bluetooth.batteryLevel))
                            .foregroundColor(batteryColor(bluetooth.batteryLevel))
                        Text("\(bluetooth.batteryLevel)%")
                            .font(.subheadline)
                        Spacer()
                        Text("Moves: \(bluetooth.moveCount)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 24)

                    CubeNetView(facelets: bluetooth.currentCubeState.asString())

                    if bluetooth.supportsGyro {
                        Toggle("Gyroscope", isOn: Binding(
                            get: { bluetooth.gyroEnabled },
                            set: { bluetooth.setGyroscopeEnabled($0) }
                        ))
                        .padding(.horizontal, 24)
                    }

                    // A user reset here is an assertion that the physical cube is solved —
                    // stronger than training's per-pair re-anchoring resets; the Solve tab
                    // re-anchors its physical-cube ledger on it.
                    Button(action: { bluetooth.assertCubeSolved() }) {
                        Label("Reset Cube", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .padding(.horizontal, 24)

                    if bluetooth.usesManualMAC {
                        Button(action: { bluetooth.forceManualMACEntry() }) {
                            Label("Enter Cube MAC Manually", systemImage: "key")
                                .frame(maxWidth: .infinity)
                                .padding()
                                .background(Color(.secondarySystemBackground))
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .padding(.horizontal, 24)
                    }
                }

                // Device list
                if case .scanning = bluetooth.connectionState {
                    if bluetooth.discoveredDevices.isEmpty {
                        CubeLoadingView(label: "Scanning for cubes…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 32)
                    } else {
                        List(bluetooth.discoveredDevices, id: \.identifier) { device in
                            DeviceRow(device: device) {
                                bluetooth.connect(to: device)
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                }

                Spacer()

                // Action button
                actionButton
                    .padding(.horizontal, 24)
                    .padding(.bottom, 32)
            }
            .navigationTitle("Cube Connect")
            .navigationBarTitleDisplayMode(.large)
            // Leaving the tab ends the scan. Without this a scan that never found the cube kept
            // the radio running across every other tab — and, since the app declares
            // `UIBackgroundModes: bluetooth-central`, after the user left the app entirely.
            .onDisappear { bluetooth.stopScanning() }
            .alert(
                "Disable gyroscope?",
                isPresented: $bluetooth.pendingGyroPrompt
            ) {
                Button("Yes") { bluetooth.setGyroscopeEnabled(false) }
                Button("No", role: .cancel) {}
            } message: {
                Text("App is not using gyroscope data. Turning off gyroscope will save cube's battery life")
            }
            .alert(
                "Enter Cube MAC Address",
                isPresented: $bluetooth.pendingMACEntry
            ) {
                TextField("aa:bb:cc:dd:ee:ff", text: $macEntryText)
                    .autocorrectionDisabled()
                Button("Connect") {
                    bluetooth.submitManualMAC(macEntryText)
                    macEntryText = ""
                }
                Button("Cancel", role: .cancel) {
                    macEntryText = ""
                    // Only a driver-initiated prompt is a precondition for the connection. Cancelling
                    // the override the user opened themselves must leave them connected.
                    if bluetooth.macEntryIsRequired { bluetooth.disconnect() }
                }
            } message: {
                Text(bluetooth.macEntryIsRequired
                     ? "Couldn't auto-detect this cube's Bluetooth MAC address. Find it with a BLE scanner app or the cube's official app, then enter it here (e.g. aa:bb:cc:dd:ee:ff). It will be remembered for next time."
                     : "This cube's MAC is partly guessed from its Bluetooth name. If moves aren't detected, find the real MAC with a BLE scanner app or the cube's official app and enter it here (e.g. aa:bb:cc:dd:ee:ff). It will be remembered for next time.")
            }
            .onChange(of: bluetooth.pendingMACEntry) { _, isPending in
                if isPending {
                    macEntryText = bluetooth.suggestedMAC ?? ""
                }
            }
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch bluetooth.connectionState {
        case .disconnected, .error:
            // Nothing to scan with until the radio is usable — the radio card says why.
            if !bluetooth.radioState.blocksScanning {
                Button(action: { bluetooth.startScanning() }) {
                    Label("Scan for Cube", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.orange)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }

        case .scanning:
            Button(action: { bluetooth.stopScanning() }) {
                Label("Stop Scanning", systemImage: "xmark.circle.fill")
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.red.opacity(0.8))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }

        case .connecting:
            Label("Connecting…", systemImage: "circle.dotted")
                .frame(maxWidth: .infinity)
                .padding()
                .background(Color.gray.opacity(0.3))
                .clipShape(RoundedRectangle(cornerRadius: 14))

        case .connected:
            Button(action: { bluetooth.disconnect() }) {
                Label("Disconnect", systemImage: "xmark.circle")
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.red.opacity(0.15))
                    .foregroundColor(.red)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private func batteryIcon(_ level: Int) -> String {
        switch level {
        case 75...: return "battery.100"
        case 50...: return "battery.75"
        case 25...: return "battery.25"
        default:    return "battery.0"
        }
    }

    private func batteryColor(_ level: Int) -> Color {
        level > 20 ? .green : .red
    }
}

// MARK: - Status Card

struct StatusCard: View {
    let state: BluetoothManager.ConnectionState

    var body: some View {
        HStack(spacing: 16) {
            Circle()
                .fill(statusColor)
                .frame(width: 14, height: 14)
                .shadow(color: statusColor.opacity(0.5), radius: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusTitle)
                    .font(.headline)
                Text(statusSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var statusColor: Color {
        switch state {
        case .disconnected:      return .gray
        case .scanning:          return .blue
        case .connecting:        return .yellow
        case .connected:         return .green
        case .error:             return .red
        }
    }
    private var statusTitle: String {
        switch state {
        case .disconnected:           return "Not Connected"
        case .scanning:               return "Scanning…"
        case .connecting:             return "Connecting…"
        case .connected(let name):    return name
        case .error(let msg):         return "Error"
        }
    }
    private var statusSubtitle: String {
        switch state {
        case .disconnected:           return "Tap scan to find your cube"
        case .scanning:               return "Looking for supported cubes"
        case .connecting:             return "Establishing connection"
        case .connected(let name):    return "Connected · \(name)"
        case .error(let msg):         return msg
        }
    }
}

// MARK: - Bluetooth radio card

extension CBManagerState {
    /// The radio can't scan, and nothing the app does will change that — the user has to.
    /// `.unknown` is deliberately excluded: it is the brief moment before CoreBluetooth reports
    /// in, and flashing an error card at every launch would be worse than showing nothing.
    var blocksScanning: Bool {
        switch self {
        case .poweredOff, .unauthorized, .unsupported, .resetting: return true
        default: return false
        }
    }
}

/// Explains a radio that can't scan and points at the one place that fixes it.
///
/// Replaces iOS's own "Turn On Bluetooth" power alert (suppressed in `BluetoothManager.init`),
/// whose Settings button opens this app's settings page — where the Bluetooth switch is the
/// *permission*, not the radio, and reads on for anyone who granted it. So the two cases get
/// different directions: the radio itself lives in Control Center / Settings ▸ Bluetooth, which
/// no public URL opens (the `App-Prefs:` scheme is private API and rejected by App Review), so
/// that case gets instructions only; the permission genuinely lives on the app's page, so that
/// case gets the button.
struct BluetoothRadioCard: View {
    let state: CBManagerState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundColor(.orange)
            Text(message)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if showsSettingsButton {
                Button("Open BLDTrainer Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    /// Screen Time / MDM restrictions also report `.unauthorized`, but the app's settings page
    /// can't lift those — sending the user there would be the original bug over again.
    private var isRestricted: Bool { CBManager.authorization == .restricted }

    private var showsSettingsButton: Bool { state == .unauthorized && !isRestricted }

    private var icon: String {
        switch state {
        case .unauthorized: return "hand.raised.fill"
        case .resetting:    return "arrow.triangle.2.circlepath"
        default:            return "exclamationmark.triangle.fill"
        }
    }

    private var title: String {
        switch state {
        case .poweredOff:   return "Bluetooth is off"
        case .unauthorized: return isRestricted ? "Bluetooth is restricted" : "Bluetooth access is off"
        case .unsupported:  return "Bluetooth unavailable"
        default:            return "Bluetooth is restarting…"
        }
    }

    private var message: String {
        switch state {
        case .poweredOff:
            return "Turn Bluetooth on in Control Center, or in the Settings app under Bluetooth. "
                 + "You can then scan for your cube right here — no need to restart the app."
        case .unauthorized:
            return isRestricted
                ? "Bluetooth use is restricted on this device (Screen Time or a device profile). "
                  + "It has to be allowed there before BLDTrainer can connect to a cube."
                : "BLDTrainer needs Bluetooth permission to talk to your smart cube. Turn on "
                  + "Bluetooth in BLDTrainer's settings."
        case .unsupported:
            return "This device doesn't support Bluetooth Low Energy, which smart cubes require."
        default:
            return "Wait a moment — the system is restarting Bluetooth."
        }
    }
}

// MARK: - Device Row

struct DeviceRow: View {
    let device: CBPeripheral
    let onConnect: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(device.name ?? "Unknown Device")
                    .font(.headline)
                Text(device.identifier.uuidString.prefix(8) + "…")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("Connect", action: onConnect)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
        }
        .padding(.vertical, 4)
    }
}

#Preview {
    ConnectView()
        .environmentObject(BluetoothManager())
}
