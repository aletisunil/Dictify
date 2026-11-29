import SwiftUI

/// Features that are still being proven out. Right now that means the ESP32
/// push-to-talk device: an M5Stack StickS3 running VoiceStick firmware, which
/// pairs over Bluetooth LE and acts as both a trigger and a microphone.
struct ExperimentalSettingsView: View {
    @EnvironmentObject var appState: AppState

    // Keep in step with `DictifySettings.stickEnabled`, which is what
    // `AppDelegate` reads.
    @AppStorage("stickEnabled") private var stickEnabled: Bool = false

    var body: some View {
        Form {
            Section("Input Device") {
                Toggle(isOn: $stickEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ESP32 push-to-talk device")
                        Text("Hold the button on the stick to dictate. Its own microphone is used, so the recording does not depend on this Mac's input.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)

                if stickEnabled {
                    statusRow("Status", appState.stickState.label, accent: appState.stickState.isReady)

                    if let firmware = appState.stickFirmware {
                        statusRow("Firmware", firmware)
                    }
                    if let battery = appState.stickBatteryPercent {
                        statusRow("Battery", appState.stickCharging ? "\(battery)%, charging" : "\(battery)%")
                    }
                    if let audio = appState.stickAudioSummary {
                        VStack(alignment: .leading, spacing: 3) {
                            statusRow("Audio", audio)
                            Text("Opus is a compression format for speech. The stick compresses your voice so it fits over Bluetooth, and Dictify expands it again before transcribing.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if stickEnabled {
                Section("Pairing") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The device has to be paired with this Mac once.")
                            .font(.system(size: 12))
                        Text("If it is not found, press the main button on the stick while it is disconnected - that puts it into pairing mode - then confirm the Bluetooth prompt. After that it reconnects on its own whenever Dictify is running.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func statusRow(_ label: String, _ value: String, accent: Bool = false) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(accent ? Color.appAccent : .secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
