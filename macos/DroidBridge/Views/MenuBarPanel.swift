import SwiftUI
import AppKit

/// Phase 6 menu bar extra: open the hub or a mirror window, push the clipboard,
/// send a file, and see connection state without leaving the current app.
struct MenuBarPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Open DroidBridge") {
            openWindow(id: "main")
            NSApplication.shared.activate()
        }

        Button("Pair New Phone…") {
            openWindow(id: "main")
            NSApplication.shared.activate()
            model.beginPairing()
        }

        Divider()

        if model.devices.isEmpty {
            Text("No phones paired")
        } else {
            ForEach(model.devices) { device in
                Menu(device.name) {
                    Text(device.connectionSummary)
                    Divider()
                    Button("Open Mirror Window") {
                        model.startMirroring(deviceID: device.id)
                        openWindow(id: "mirror", value: device.id)
                    }
                    .disabled(device.wiFi != .connected)

                    Button("Sync Clipboard") {
                        model.syncClipboard(deviceID: device.id)
                    }
                    .disabled(device.wiFi != .connected)

                    Button("Send File…") {
                        sendFile(to: device.id)
                    }
                    .disabled(device.wiFi != .connected)
                }
            }
        }

        Divider()

        Text(model.devices.isEmpty
             ? "Waiting for a phone"
             : (model.devices.count == 1 ? "1 phone paired" : "\(model.devices.count) phones paired"))

        Button("Quit DroidBridge") {
            NSApplication.shared.terminate(nil)
        }
    }

    private func sendFile(to deviceID: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Send"
        panel.message = "Choose a file to send to the phone's Downloads folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.sendFile(deviceID: deviceID, url: url)
    }
}
