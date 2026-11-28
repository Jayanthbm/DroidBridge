import SwiftUI
import AppKit

@main
struct DroidBridgeApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("DroidBridge", id: "main") {
            RootView()
                .environment(model)
        }
        .defaultSize(width: 1000, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}

            CommandMenu("Device") {
                Button("Pair New Phone…") {
                    model.beginPairing()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(model.isPairingPresented)

                if let deviceID = model.selectedDeviceID {
                    Button("Sync Clipboard") {
                        model.syncClipboard(deviceID: deviceID)
                    }
                    .keyboardShortcut("c", modifiers: [.command, .shift])

                    Button("Send File…") {
                        FilePicker.send(to: deviceID, model: model)
                    }
                    .keyboardShortcut("f", modifiers: [.command, .shift])

                    Divider()

                    Button("Disconnect") {
                        model.disconnect(deviceID: deviceID)
                    }
                }
            }
        }

        WindowGroup("Phone Mirror", id: "mirror", for: String.self) { $deviceID in
            if let deviceID {
                MirrorWindowView(deviceID: deviceID)
                    .environment(model)
            } else {
                ContentUnavailableView("No Phone Selected", systemImage: "iphone.gen3")
                    .frame(minWidth: 360, minHeight: 600)
            }
        }
        .defaultSize(width: 400, height: 840)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        MenuBarExtra("DroidBridge", systemImage: "laptopcomputer.and.iphone") {
            MenuBarPanel()
                .environment(model)
        }
        .menuBarExtraStyle(.menu)
    }
}

// MARK: - File picker

@MainActor
enum FilePicker {
    static func send(to deviceID: String, model: AppModel) {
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
