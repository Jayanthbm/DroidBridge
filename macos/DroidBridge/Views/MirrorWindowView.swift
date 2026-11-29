import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MirrorWindowView: View {
    let deviceID: String

    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isDropTargeted = false

    private var device: PhoneDevice? { model.device(withID: deviceID) }
    private var stream: MirrorStream { model.mirrorStream(for: deviceID) }
    private var isFocused: Bool { controlActiveState == .key && model.focusedDeviceID == deviceID }
    private var isFramed: Bool { device?.settings.showWindowFrame ?? true }
    private var showsShortcuts: Bool { device?.settings.showShortcuts ?? false }

    /// The phone's own panel shape, so the window is the right size before video arrives.
    private var displayAspect: CGFloat { model.displayAspect(for: deviceID) }

    /// Window height derived from the real panel: physical inches × a Mac-friendly scale.
    private var displayHeight: CGFloat { model.displayHeight(for: deviceID) }

    var body: some View {
        ZStack {
            Color.black

            if let device {
                stage(device)
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    var accepted = false
                    for provider in providers {
                        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
                        accepted = true
                        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                            let url: URL?
                            if let data = item as? Data {
                                url = URL(dataRepresentation: data, relativeTo: nil)
                            } else if let itemURL = item as? URL {
                                url = itemURL
                            } else {
                                url = nil
                            }
                            guard let url else { return }
                            Task { @MainActor in
                                model.sendFile(deviceID: deviceID, url: url)
                            }
                        }
                    }
                    return accepted
                }
                .overlay {
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                AppTheme.accent,
                                style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                            )
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Mirroring Ended",
                    systemImage: "iphone.slash",
                    description: Text("This phone is no longer connected.")
                )
            }
        }
        .frame(minWidth: 300, minHeight: 480)
        .onAppear {
            model.focus(deviceID: deviceID)
            stream.beginSession()
        }
        .onChange(of: stream.isStopped) { _, stopped in
            if stopped {
                dismissWindow(id: "mirror", value: deviceID)
            }
        }
        .onChange(of: controlActiveState) { _, newValue in
            if newValue == .key {
                model.focus(deviceID: deviceID)
            } else {
                model.clearFocus(deviceID: deviceID)
            }
        }
        .background(WindowAspectView(aspect: displayAspect, preferredHeight: displayHeight))
        .onDisappear {
            // Closing the window means "stop mirroring". A window closed because
            // the phone stopped (or the session dropped) must not send a stop.
            if !stream.isStopped {
                model.stopMirroring(deviceID: deviceID)
            }
        }
    }

    // MARK: Stage

    /// The window is just the phone, scrcpy style, with a single toggle on the
    /// trailing edge that reveals the navigation and session shortcuts.
    private func stage(_ device: PhoneDevice) -> some View {
        PhoneBezelView(
            device: device,
            focused: isFocused,
            stream: stream,
            mock: model.isDemoMode,
            framed: isFramed
        )
        .aspectRatio(displayAspect, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            // A dropped link must not look like a live picture of the phone.
            if device.wiFi != .connected && stream.hasVideo {
                offlineOverlay(device)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if showsShortcuts {
                shortcutBar(device)
                    .padding(.bottom, 18)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
        .overlay(alignment: .trailing) {
            shortcutsToggle(device)
                .padding(.trailing, 10)
        }
    }

    private func offlineOverlay(_ device: PhoneDevice) -> some View {
        ZStack {
            Color.black.opacity(0.6)
            VStack(spacing: 9) {
                if device.wiFi == .reconnecting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                Text(device.wiFi == .reconnecting
                     ? "Reconnecting to \(device.name)…"
                     : "\(device.name) is offline")
                    .font(.system(size: 12, weight: .semibold))
                Text("This is the last frame the phone sent.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
        }
        .allowsHitTesting(false)
    }

    // MARK: Shortcuts

    private func shortcutsToggle(_ device: PhoneDevice) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) {
                model.setShortcuts(deviceID: deviceID, enabled: !device.settings.showShortcuts)
            }
        } label: {
            Image(systemName: device.settings.showShortcuts
                  ? "chevron.backward.circle.fill"
                  : "chevron.backward.circle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(device.settings.showShortcuts ? AppTheme.accent : .secondary)
                .frame(width: 26, height: 40)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .rect(cornerRadius: 13))
        .help(device.settings.showShortcuts
              ? "Hide the back, home and recents shortcuts"
              : "Show the back, home and recents shortcuts")
    }

    private func shortcutBar(_ device: PhoneDevice) -> some View {
        HStack(spacing: 4) {
            navButton(.back, title: "Back", symbol: "chevron.backward")
            navButton(.home, title: "Home", symbol: "circle")
            navButton(.recents, title: "Recents", symbol: "square")

            Rectangle()
                .fill(.white.opacity(0.14))
                .frame(width: 1, height: 16)
                .padding(.horizontal, 3)

            iconButton(
                device.settings.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                help: device.settings.audioEnabled ? "Mute phone audio" : "Unmute phone audio"
            ) {
                model.setAudio(deviceID: deviceID, enabled: !device.settings.audioEnabled)
            }

            iconButton("doc.on.clipboard", help: "Sync clipboard") {
                model.syncClipboard(deviceID: deviceID)
            }

            iconButton("stop.fill", help: "Stop mirroring") {
                model.stopMirroring(deviceID: deviceID)
                dismissWindow(id: "mirror", value: deviceID)
            }
        }
        .padding(6)
        .glassEffect(.regular, in: .capsule)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 22)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func navButton(_ navigation: HIDNavigation, title: String, symbol: String) -> some View {
        Button {
            model.sendNavigation(navigation, to: deviceID)
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(device?.bluetooth != .connected)
        .help(device?.bluetooth == .connected
              ? "Send \(title) to the phone"
              : "Pair Bluetooth HID to send \(title)")
    }
}

// MARK: - Phone bezel

struct PhoneBezelView: View {
    let device: PhoneDevice
    let focused: Bool
    let stream: MirrorStream
    let mock: Bool
    var framed: Bool = true

    private struct MockApp: Identifiable {
        let id: String
        let symbol: String
        let name: String
        let tint: Color
    }

    private let apps: [MockApp] = [
        MockApp(id: "phone", symbol: "phone.fill", name: "Phone", tint: .green),
        MockApp(id: "messages", symbol: "message.fill", name: "Messages", tint: .green),
        MockApp(id: "camera", symbol: "camera.fill", name: "Camera", tint: .gray),
        MockApp(id: "maps", symbol: "map.fill", name: "Maps", tint: .blue),
        MockApp(id: "browser", symbol: "safari.fill", name: "Browser", tint: .cyan),
        MockApp(id: "music", symbol: "music.note", name: "Music", tint: .pink),
        MockApp(id: "photos", symbol: "photo.fill", name: "Photos", tint: .orange),
        MockApp(id: "settings", symbol: "gearshape.fill", name: "Settings", tint: .gray)
    ]

    private var outerRadius: CGFloat { framed ? 42 : 14 }
    private var screenRadius: CGFloat { framed ? 36 : 10 }
    private var bezelInset: CGFloat { framed ? 7 : 0 }

    var body: some View {
        ZStack {
            if framed {
                RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.16, green: 0.17, blue: 0.21),
                                Color(red: 0.07, green: 0.08, blue: 0.10)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.55), radius: 34, y: 18)
            }

            screen
                .padding(bezelInset)
                .clipShape(RoundedRectangle(cornerRadius: screenRadius, style: .continuous))

            // The focus hint appears only when Bluetooth input can actually be routed.
            if device.bluetooth == .connected && !focused {
                RoundedRectangle(cornerRadius: screenRadius, style: .continuous)
                    .fill(.black.opacity(0.22))
                    .padding(bezelInset)
                    .overlay {
                        Text("Click to focus")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                    }
            }

        }
    }

    @ViewBuilder
    private var screen: some View {
        if stream.hasVideo {
            VideoSurfaceView(displayLayer: stream.displayLayer)
                .background(Color.black)
        } else if mock {
            mockScreen
        } else {
            ZStack {
                Color.black
                VStack(spacing: 10) {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 28, weight: .light))
                    Text("Waiting for phone stream")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Approve the screen-capture prompt on your phone.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    private var mockScreen: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let scale = max(width / 300, 0.75)

            ZStack(alignment: .top) {
                LinearGradient(
                    colors: [
                        Color(red: 0.10, green: 0.24, blue: 0.62),
                        Color(red: 0.24, green: 0.10, blue: 0.48),
                        Color(red: 0.06, green: 0.08, blue: 0.16)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                Circle()
                    .fill(Color(red: 0.36, green: 0.65, blue: 1.0).opacity(0.45))
                    .frame(width: 220 * scale, height: 220 * scale)
                    .blur(radius: 55)
                    .offset(x: -70 * scale, y: 30 * scale)

                Circle()
                    .fill(Color(red: 0.85, green: 0.32, blue: 0.82).opacity(0.32))
                    .frame(width: 210 * scale, height: 210 * scale)
                    .blur(radius: 65)
                    .offset(x: 100 * scale, y: 210 * scale)

                VStack(spacing: 0) {
                    statusBar(scale: scale)
                    Spacer(minLength: 8 * scale)
                    clock(scale: scale)
                    Spacer(minLength: 12 * scale)
                    searchBar(scale: scale)
                    Spacer(minLength: 14 * scale)
                    appGrid(scale: scale)
                    Spacer(minLength: 10 * scale)
                    dock(scale: scale)
                        .padding(.bottom, 10 * scale)
                }
                .padding(.horizontal, 14 * scale)

                // Bluetooth HID pointer
                Image(systemName: "cursorarrow")
                    .font(.system(size: 18 * scale, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.7), radius: 2, x: 1, y: 2)
                    .offset(x: 55 * scale, y: 190 * scale)
            }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.black.opacity(0.85))
                    .frame(width: 28 * scale, height: 7 * scale)
                    .padding(.top, 7 * scale)
            }
        }
    }

    private func statusBar(scale: CGFloat) -> some View {
        HStack {
            Text("9:41")
                .font(.system(size: 10.5 * scale, weight: .semibold))
            Spacer()
            HStack(spacing: 4 * scale) {
                Image(systemName: "cellularbars")
                Image(systemName: "wifi")
                Image(systemName: "battery.75percent")
                Text("\(device.batteryLevel)%")
            }
            .font(.system(size: 9.5 * scale, weight: .medium))
        }
        .foregroundStyle(.white)
        .padding(.top, 17 * scale)
    }

    private func clock(scale: CGFloat) -> some View {
        VStack(spacing: 2 * scale) {
            Text("9:41")
                .font(.system(size: 54 * scale, weight: .light, design: .rounded))
                .foregroundStyle(.white)
            Text("Friday, November 27")
                .font(.system(size: 11 * scale, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
        }
    }

    private func searchBar(scale: CGFloat) -> some View {
        HStack(spacing: 6 * scale) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10 * scale, weight: .semibold))
            Text("Search")
                .font(.system(size: 10 * scale, weight: .medium))
            Spacer()
        }
        .foregroundStyle(.white.opacity(0.75))
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 8 * scale)
        .background(.white.opacity(0.14), in: .capsule)
    }

    private func appGrid(scale: CGFloat) -> some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 9 * scale), count: 4),
            spacing: 11 * scale
        ) {
            ForEach(apps) { app in
                VStack(spacing: 5 * scale) {
                    RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                        .fill(app.tint.opacity(0.82))
                        .overlay {
                            Image(systemName: app.symbol)
                                .font(.system(size: 17 * scale, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(height: 42 * scale)
                        .overlay {
                            RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 0.7)
                        }
                    Text(app.name)
                        .font(.system(size: 7.5 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
            }
        }
    }

    private func dock(scale: CGFloat) -> some View {
        HStack(spacing: 13 * scale) {
            ForEach(["phone.fill", "message.fill", "safari.fill", "music.note"], id: \.self) { symbol in
                Image(systemName: symbol)
                    .font(.system(size: 15 * scale, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 35 * scale, height: 35 * scale)
                    .background(.white.opacity(0.15), in: .rect(cornerRadius: 10 * scale))
            }
        }
        .padding(7 * scale)
        .background(.white.opacity(0.10), in: .rect(cornerRadius: 17 * scale))
    }
}

// MARK: - Window aspect

private struct WindowAspectView: NSViewRepresentable {
    let aspect: CGFloat
    /// Height taken from the phone's real panel size, before the visible screen caps it.
    let preferredHeight: CGFloat

    final class Coordinator {
        var lastAspect: CGFloat = 0
        var lastHeight: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard aspect > 0 else { return }
        guard abs(context.coordinator.lastAspect - aspect) > 0.001
            || abs(context.coordinator.lastHeight - preferredHeight) > 0.5 else { return }
        context.coordinator.lastAspect = aspect
        context.coordinator.lastHeight = preferredHeight
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            window.contentAspectRatio = NSSize(width: aspect, height: 1)
            let available = (window.screen?.visibleFrame.height ?? 860) - 60
            var height = min(max(preferredHeight, 480), available)
            var width = height * aspect
            if width < 300 {
                width = 300
                height = width / aspect
            }
            if width > 1200 {
                width = 1200
                height = width / aspect
            }
            window.setContentSize(NSSize(width: width, height: height))
        }
    }
}
