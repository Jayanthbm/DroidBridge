import SwiftUI
import AppKit
import UniformTypeIdentifiers
import os

private let inputLog = Logger(subsystem: "com.jayanth.droidbridge", category: "input")

struct MirrorWindowView: View {
    let deviceID: String

    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isDropTargeted = false
    @State private var isHovering = false
    /// The glass shell starts hidden and appears only while the pointer is at
    /// the top of the mirror.
    @State private var isChromeVisible = false

    private var device: PhoneDevice? { model.device(withID: deviceID) }
    private var stream: MirrorStream { model.mirrorStream(for: deviceID) }
    private var showsShortcuts: Bool { device?.settings.showShortcuts ?? false }

    /// The phone's own panel shape, so the window is the right size before video arrives.
    private var displayAspect: CGFloat { model.displayAspect(for: deviceID) }

    /// Window height derived from the real panel: physical inches × a Mac-friendly scale.
    private var displayHeight: CGFloat { model.displayHeight(for: deviceID) }

    /// The window keeps the framed aspect at all times; the glass fades in
    /// around the screen instead of resizing, so the phone never moves when
    /// the chrome is revealed.
    private var windowAspect: CGFloat {
        let width = displayHeight * displayAspect + 2 * (MirrorFrame.sideGap + MirrorFrame.bezel)
        let height = displayHeight + MirrorFrame.frameHeight
        return width / height
    }

    private var preferredWindowHeight: CGFloat { displayHeight + MirrorFrame.frameHeight }

    var body: some View {
        GeometryReader { proxy in
            let layout = MirrorFrameLayout(size: proxy.size, framed: true)

            ZStack {
                windowFrameBackground(layout)
                    .opacity(isChromeVisible ? 1 : 0)

                if let device {
                    screenStage(device, layout: layout)
                } else {
                    mirroringEnded
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: layout.outerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: layout.outerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.62), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1.2
                    )
                    .opacity(isChromeVisible ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.18), value: isChromeVisible)
            .background {
                MirrorWindowChrome(
                    aspect: windowAspect,
                    preferredHeight: preferredWindowHeight,
                    isHovering: $isHovering,
                    isChromeVisible: $isChromeVisible,
                    shortcutsOn: showsShortcuts,
                    onHome: { model.sendNavigation(.home, to: deviceID) },
                    onToggleShortcuts: {
                        model.setShortcuts(deviceID: deviceID, enabled: !showsShortcuts)
                    }
                )
            }
        }
        .ignoresSafeArea()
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
            inputLog.debug("control active state=\(String(describing: newValue), privacy: .public)")
            if newValue == .key {
                model.focus(deviceID: deviceID)
            } else {
                model.clearFocus(deviceID: deviceID)
            }
        }
        .onDisappear {
            // Closing the window means "stop mirroring". A window closed because
            // the phone stopped (or the session dropped) must not send a stop.
            if !stream.isStopped {
                model.stopMirroring(deviceID: deviceID)
            }
        }
    }

    // MARK: Stage

    /// The mirror window is a phone screen inside a smoked-glass window frame.
    /// The frame and bezel are drawn here; the phone itself stays a bare screen.
    private func screenStage(_ device: PhoneDevice, layout: MirrorFrameLayout) -> some View {
        let screen = stage(device)
            .overlay {
                // The phone paints its own HID arrow into the video, so the
                // local pointer becomes a ring to keep the two apart.
                if device.bluetooth == .connected {
                    HidPointerOverlay(
                        tint: AppTheme.accent,
                        bottomInset: showsShortcuts && isHovering ? 68 : 0
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: layout.screenRadius, style: .continuous))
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
                    RoundedRectangle(cornerRadius: max(layout.screenRadius - 7, 10), style: .continuous)
                        .strokeBorder(
                            AppTheme.accent,
                            style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                        )
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: layout.screenRadius, style: .continuous)
                    .strokeBorder(.white.opacity(isChromeVisible ? 0.12 : 0.26), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(
                color: .black.opacity(isChromeVisible ? 0 : 0.35),
                radius: isChromeVisible ? 0 : 10,
                x: 0,
                y: isChromeVisible ? 0 : 5
            )

        return screen
            .padding(layout.bezel)
            .background {
                screenBezel(layout)
                    .opacity(isChromeVisible ? 1 : 0)
            }
            .padding(.horizontal, layout.sideGap)
            .padding(.top, layout.topBar + layout.topGap)
            .padding(.bottom, layout.bottomGap)
    }

    /// Smoked-glass window shell that hosts the traffic lights and the toolbar.
    private func windowFrameBackground(_ layout: MirrorFrameLayout) -> some View {
        RoundedRectangle(cornerRadius: layout.outerRadius, style: .continuous)
            .fill(
                LinearGradient(
                    stops: [
                        .init(color: Color(red: 0.73, green: 0.72, blue: 0.69), location: 0.0),
                        .init(color: Color(red: 0.66, green: 0.65, blue: 0.63), location: 0.24),
                        .init(color: Color(red: 0.58, green: 0.57, blue: 0.57), location: 0.52),
                        .init(color: Color(red: 0.50, green: 0.49, blue: 0.51), location: 0.78),
                        .init(color: Color(red: 0.42, green: 0.42, blue: 0.44), location: 1.0)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                RoundedRectangle(cornerRadius: layout.outerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.28), .clear, .black.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .blendMode(.softLight)
            }
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [.black.opacity(0.62), .black.opacity(0.40), .black.opacity(0.10)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: layout.topBar + 26)
            }
            .overlay(alignment: .top) {
                // Keep the native titlebar strip a shade darker than the silver
                // rim so the traffic lights and toolbar glyphs stay legible.
                Color.black.opacity(0.16)
                    .frame(height: layout.topBar)
            }
    }

    /// The thin dark band between the glass shell and the phone screen.
    private func screenBezel(_ layout: MirrorFrameLayout) -> some View {
        RoundedRectangle(cornerRadius: layout.screenRadius + layout.bezel, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.17, green: 0.17, blue: 0.18),
                        Color(red: 0.04, green: 0.04, blue: 0.05)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay {
                RoundedRectangle(cornerRadius: layout.screenRadius + layout.bezel, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.26), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            }
    }

    private func stage(_ device: PhoneDevice) -> some View {
        PhoneBezelView(
            device: device,
            stream: stream,
            mock: model.isDemoMode,
            framed: false
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            // A dropped link must not look like a live picture of the phone.
            if device.wiFi != .connected && stream.hasVideo {
                offlineOverlay(device)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if showsShortcuts && isHovering {
                shortcutBar(device)
                    .padding(.bottom, 18)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
        }
    }

    private var mirroringEnded: some View {
        ZStack {
            Color.black
            ContentUnavailableView(
                "Mirroring Ended",
                systemImage: "iphone.slash",
                description: Text("This phone is no longer connected.")
            )
            .foregroundStyle(.white)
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
        .glassEffect(.regular.tint(.black.opacity(0.38)), in: .capsule)
        .shadow(color: .black.opacity(0.28), radius: 16, y: 7)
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
                .font(.system(size: 11.5, weight: .medium))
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

// MARK: - Local pointer

/// Android draws the Bluetooth HID pointer inside the mirrored picture. While
/// the Mac pointer is over that picture, the system arrow would sit next to the
/// phone's arrow and the two are indistinguishable, so the system cursor is
/// hidden here and replaced with an accent ring: the ring is always where the
/// Mac mouse is, the arrow is always where the phone paints the HID pointer.
private struct HidPointerOverlay: NSViewRepresentable {
    let tint: Color
    /// Kept clear at the bottom so the shortcut strip shows a real pointer over
    /// its buttons.
    let bottomInset: CGFloat

    func makeNSView(context: Context) -> LocalPointerView {
        let view = LocalPointerView()
        view.tint = NSColor(tint)
        view.bottomInset = bottomInset
        return view
    }

    func updateNSView(_ nsView: LocalPointerView, context: Context) {
        nsView.tint = NSColor(tint)
        nsView.bottomInset = bottomInset
    }

    static func dismantleNSView(_ nsView: LocalPointerView, coordinator: ()) {
        nsView.teardown()
    }
}

/// Transparent tracking surface: it hides the system cursor and draws the local
/// pointer ring. Hit testing stays off so clicks, drops and keyboard focus keep
/// going to the views underneath.
final class LocalPointerView: NSView, @unchecked Sendable {
    /// 1×1 transparent cursor used instead of `NSCursor.hide()`. AppKit runs a
    /// cursor-update pass on mouse movement, and a hide/unhide count cannot
    /// survive it, so the system arrow kept reappearing on top of the phone's
    /// HID pointer. Setting an invisible cursor is idempotent and leaves no
    /// count to leak.
    static let invisiblePointer: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()
            return true
        }
        return NSCursor(image: image, hotSpot: .zero)
    }()

    var tint: NSColor = .controlAccentColor {
        didSet { needsDisplay = true }
    }

    var bottomInset: CGFloat = 0 {
        didSet {
            guard bottomInset != oldValue else { return }
            updateTrackingAreas()
            window?.invalidateCursorRects(for: self)
        }
    }

    private var tracking: NSTrackingArea?
    private var cursorHidden = false
    /// `CGDisplayHideCursor` keeps a reference count, so hide exactly once.
    private var displayCursorHidden = false
    private var ring: CGPoint?
    private var observers: [NSObjectProtocol] = []
    /// The ring is re-anchored to the real cursor position at display rate.
    /// Tracking-area events alone drifted: a missed move left the ring behind
    /// while the system arrow (and the phone's HID arrow) kept moving, which
    /// read as three separate cursors on screen.
    private var ringTimer: Timer?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Region that takes over the pointer. The video only: the window chrome
    /// keeps the normal arrow so traffic lights and toolbar stay precise.
    private var trackRect: NSRect {
        NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height - bottomInset, 0))
    }

    /// Second layer of defence: a cursor rect makes the window install the
    /// invisible cursor itself, so the arrow cannot come back between moves.
    override func resetCursorRects() {
        super.resetCursorRects()
        guard !trackRect.isEmpty else { return }
        addCursorRect(trackRect, cursor: Self.invisiblePointer)
    }

    override func cursorUpdate(with event: NSEvent) {
        Self.invisiblePointer.set()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        if let ring, !trackRect.contains(ring) {
            releaseCursor()
        } else {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: trackRect,
            options: [.mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
        if let ring, !trackRect.contains(ring) {
            releaseCursor()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else {
            releaseCursor()
            return
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseCursor() }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseCursor() }
        })
        // A hidden display cursor must never outlive the app.
        observers.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseCursor() }
        })
    }

    /// Unhide the system cursor and drop the window notifications. Called when
    /// the mirror window goes away or the HID session stops.
    func teardown() {
        releaseCursor()
        removeObservers()
    }

    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseDragged(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) { releaseCursor() }

    private func track(_ event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard trackRect.contains(location) else {
            releaseCursor()
            return
        }
        hideSystemCursor()
        startRingTimer()
        refreshRing()
    }

    /// Anchors the ring to where the pointer actually is right now.
    private func refreshRing() {
        guard let window, window.isKeyWindow else { return }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let location = convert(inWindow, from: nil)
        guard trackRect.contains(location) else {
            releaseCursor()
            return
        }
        guard ring != location else { return }
        ring = location
        needsDisplay = true
    }

    private func startRingTimer() {
        guard ringTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshRing() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ringTimer = timer
    }

    private func stopRingTimer() {
        ringTimer?.invalidate()
        ringTimer = nil
    }

    /// Hides the system arrow at the display level. The 1×1 `NSCursor` alone
    /// was not enough: any view without a cursor rect (SwiftUI controls, the
    /// video layer, the phone picture itself) let AppKit put the arrow back.
    private func hideSystemCursor() {
        if !displayCursorHidden {
            CGDisplayHideCursor(CGMainDisplayID())
            displayCursorHidden = true
        }
        Self.invisiblePointer.set()
        cursorHidden = true
    }

    private func showSystemCursor() {
        if displayCursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            displayCursorHidden = false
        }
    }

    /// Puts the system cursor back. Safe to call repeatedly and from the
    /// teardown paths, so a hidden cursor can never outlive the overlay.
    func releaseCursor() {
        stopRingTimer()
        showSystemCursor()
        if cursorHidden {
            // Restoring the arrow explicitly beats relying on the cursor-rect
            // pass: the pointer may already be over a control that has no
            // cursor rect of its own.
            NSCursor.arrow.set()
            cursorHidden = false
        }
        guard ring != nil else { return }
        ring = nil
        needsDisplay = true
    }

    private func removeObservers() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let point = ring else { return }

        // A soft shadow under everything keeps the marker legible on white and
        // black app surfaces alike.
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()

        let radius: CGFloat = 10
        // Crosshair ticks give the marker a shape no pointer arrow has, so the
        // Mac marker and the phone's HID arrow can never be mistaken.
        let ticks = NSBezierPath()
        for angle in stride(from: 0.0, to: 360.0, by: 90.0) {
            let radians = angle * .pi / 180
            let inner = NSPoint(
                x: point.x + cos(radians) * (radius + 2.5),
                y: point.y + sin(radians) * (radius + 2.5)
            )
            let outer = NSPoint(
                x: point.x + cos(radians) * (radius + 6.5),
                y: point.y + sin(radians) * (radius + 6.5)
            )
            ticks.move(to: inner)
            ticks.line(to: outer)
        }

        let circle = NSBezierPath(ovalIn: NSRect(
            x: point.x - radius,
            y: point.y - radius,
            width: radius * 2,
            height: radius * 2
        ))

        // Dark halo keeps the ring readable over light app surfaces.
        NSColor.black.withAlphaComponent(0.45).setStroke()
        circle.lineWidth = 5.5
        circle.stroke()
        ticks.lineWidth = 5.0
        ticks.lineCapStyle = .round
        ticks.stroke()

        // White edge separates the accent ring from same-coloured phone UI.
        NSColor.white.withAlphaComponent(0.95).setStroke()
        circle.lineWidth = 3.2
        circle.stroke()
        ticks.lineWidth = 2.8
        ticks.stroke()

        tint.setStroke()
        circle.lineWidth = 1.6
        circle.stroke()
        ticks.lineWidth = 1.4
        ticks.stroke()

        let dot = NSBezierPath(ovalIn: NSRect(
            x: point.x - 2.5,
            y: point.y - 2.5,
            width: 5,
            height: 5
        ))
        tint.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        dot.lineWidth = 1
        dot.stroke()

        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Window frame metrics

private enum MirrorFrame {
    /// Outer smoked-glass frame corner.
    static let outerRadius: CGFloat = 26
    /// Dark band between the glass and the phone screen.
    static let bezel: CGFloat = 4
    /// Glass visible to the left and right of the phone.
    static let sideGap: CGFloat = 9
    /// Glass visible underneath the phone.
    static let bottomGap: CGFloat = 9
    /// Titlebar strip that hosts the traffic lights and toolbar.
    static let topBar: CGFloat = 30
    /// Breathing room between the titlebar and the bezel.
    static let topGap: CGFloat = 0

    static var frameHeight: CGFloat { topBar + topGap + 2 * bezel + bottomGap }
}

private struct MirrorFrameLayout {
    let framed: Bool
    let outerRadius: CGFloat
    let screenRadius: CGFloat
    let bezel: CGFloat
    let sideGap: CGFloat
    let bottomGap: CGFloat
    let topBar: CGFloat
    let topGap: CGFloat

    init(size: CGSize, framed: Bool) {
        self.framed = framed
        guard framed else {
            let radius = min(64, max(24, size.width * 0.14))
            outerRadius = radius
            screenRadius = radius
            bezel = 0
            sideGap = 0
            bottomGap = 0
            topBar = 0
            topGap = 0
            return
        }

        bezel = MirrorFrame.bezel
        sideGap = MirrorFrame.sideGap
        bottomGap = MirrorFrame.bottomGap
        topBar = MirrorFrame.topBar
        topGap = MirrorFrame.topGap
        outerRadius = MirrorFrame.outerRadius

        let screenWidth = max(size.width - 2 * (sideGap + bezel), 0)
        screenRadius = min(60, max(28, screenWidth * 0.124))
    }
}

// MARK: - Phone bezel

struct PhoneBezelView: View {
    let device: PhoneDevice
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
    private var screenRadius: CGFloat { framed ? 36 : 0 }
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

// MARK: - Window chrome

private struct MirrorWindowChrome: NSViewRepresentable {
    let aspect: CGFloat
    /// Height taken from the phone's real panel, plus the frame when it is shown.
    let preferredHeight: CGFloat
    /// Driven by the AppKit probe so the shortcut bar also appears over the video layer.
    @Binding var isHovering: Bool
    @Binding var isChromeVisible: Bool
    let shortcutsOn: Bool
    let onHome: () -> Void
    let onToggleShortcuts: () -> Void

    private static let toolbarIdentifier = "DroidBridge.MirrorToolbar"
    /// How far down from the top edge the pointer has to be to reveal the chrome.
    private static let topRevealHeight: CGFloat = 86

    final class Coordinator: @unchecked Sendable {
        var lastAspect: CGFloat = 0
        var lastHeight: CGFloat = 0
        var didStyle = false
        var didPlace = false
        var styledWindow: NSWindow?
        var placedWindow: NSWindow?
        var toolbarController: NSTitlebarAccessoryViewController?
        var toolbarHost: NSHostingView<MirrorToolbarIcons>?
        var toolbarWindow: NSWindow?
        var toolbarLaidOut = false
        var isInstalling = false
        var lastChromeVisible: Bool?
        var topHoverTimer: Timer?
        var lastTopHover = false

        deinit {
            topHoverTimer?.invalidate()
        }
    }

    /// A transparent probe that tells the window when the pointer arrives so the
    /// shortcut bar can stay out of the picture until it is needed.
    final class HoverProbe: NSView, @unchecked Sendable {
        var onHover: ((Bool) -> Void)?
        var onWindow: (() -> Void)?
        var didStartInstall = false
        private var trackingAreaRef: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            onWindow?()
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let probe = HoverProbe(frame: .zero)
        probe.onHover = { inside in
            inputLog.notice("window hover=\(inside, privacy: .public)")
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.16)) {
                    isHovering = inside
                }
            }
        }
        // titlebar accessories have to be installed from a view that is already
        // attached to the window; viewDidMoveToWindow is the reliable moment.
        probe.onWindow = { [weak probe] in
            guard let probe, !probe.didStartInstall else { return }
            probe.didStartInstall = true
            context.coordinator.isInstalling = true
            installChrome(for: probe, coordinator: context.coordinator, attempt: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak probe] in
            guard let probe, !probe.didStartInstall else { return }
            probe.didStartInstall = true
            context.coordinator.isInstalling = true
            installChrome(for: probe, coordinator: context.coordinator, attempt: 0)
        }
        startTopHoverTracking(probe: probe, coordinator: context.coordinator)
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            style(window, coordinator: context.coordinator)
            if context.coordinator.isInstalling {
                if let host = context.coordinator.toolbarHost {
                    setToolbarVisibility(host)
                }
                setControls(window, coordinator: context.coordinator)
                return
            }
            let toolbarChanged = updateToolbar(window, coordinator: context.coordinator)
            setControls(window, coordinator: context.coordinator)
            // Keep the zoom control greyed out: the phone panel should keep its
            // aspect and the window is resized from its edges instead.
            window.standardWindowButton(.zoomButton)?.isEnabled = false

            guard aspect > 0 else { return }
            let needsSize = abs(context.coordinator.lastAspect - aspect) > 0.001
                || abs(context.coordinator.lastHeight - preferredHeight) > 0.5
            guard needsSize || toolbarChanged
                || !context.coordinator.didPlace
                || context.coordinator.placedWindow !== window else { return }
            applyWindowSize(window, coordinator: context.coordinator)
        }
    }

    /// Applies the phone's aspect-constrained content size. Installing the
    /// titlebar accessory grows the window frame, so the content has to be
    /// re-fitted afterwards or its bottom edge is clipped behind the bar.
    private func applyWindowSize(_ window: NSWindow, coordinator: Coordinator) {
        guard aspect > 0 else { return }
        coordinator.lastAspect = aspect
        coordinator.lastHeight = preferredHeight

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
        if !coordinator.didPlace || coordinator.placedWindow !== window {
            coordinator.didPlace = true
            coordinator.placedWindow = window
            placeOnScreen(window)
        }
        // The window shadow samples the content's alpha channel, so the
        // rounded frame needs a fresh pass whenever its shape changes.
        window.invalidateShadow()
    }

    /// SwiftUI can attach the probe before the window has finished settling,
    /// and a titlebar accessory added too early can be dropped by AppKit. Keep
    /// re-asserting it for a few seconds so the controls survive window setup.
    private func installChrome(for probe: HoverProbe, coordinator: Coordinator, attempt: Int) {
        if let window = probe.window {
            style(window, coordinator: coordinator)
            let toolbarChanged = updateToolbar(window, coordinator: coordinator)
            setControls(window, coordinator: coordinator)
            if toolbarChanged {
                applyWindowSize(window, coordinator: coordinator)
                // AppKit grows the frame once the accessory is laid out; refit the
                // content a beat later so the bottom of the screen is not clipped.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak window] in
                    guard let window else { return }
                    applyWindowSize(window, coordinator: coordinator)
                }
            } else {
                coordinator.isInstalling = false
                return
            }
        }
        guard attempt < 12 else {
            coordinator.isInstalling = false
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak probe] in
            guard let probe else {
                coordinator.isInstalling = false
                return
            }
            installChrome(for: probe, coordinator: coordinator, attempt: attempt + 1)
        }
    }

    /// Place the first mirror window on the primary display so it is always
    /// reachable; afterwards the user is free to drag it anywhere.
    private func placeOnScreen(_ window: NSWindow) {
        let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.main
            ?? window.screen
        guard let screen else { return }
        let visible = screen.visibleFrame
        let frame = window.frame
        let origin = NSPoint(
            x: visible.midX - frame.width / 2,
            y: visible.midY - frame.height / 2
        )
        window.setFrameOrigin(origin)
    }

    private func style(_ window: NSWindow, coordinator: Coordinator) {
        if coordinator.didStyle, coordinator.styledWindow === window {
            return
        }
        coordinator.didStyle = true
        coordinator.styledWindow = window
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.acceptsMouseMovedEvents = true
        window.hasShadow = isChromeVisible
        window.isMovableByWindowBackground = false

        setControls(window, coordinator: coordinator)
        window.invalidateShadow()
    }

    /// The traffic lights belong to the glass chrome, so they come and go with
    /// it and leave the bare floating screen untouched.
    private func setControls(_ window: NSWindow, coordinator: Coordinator) {
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        for button in buttons {
            button.isHidden = !isChromeVisible
            button.alphaValue = isChromeVisible ? 1 : 0
        }
        window.hasShadow = isChromeVisible
        if let zoom = window.standardWindowButton(.zoomButton) {
            zoom.isEnabled = false
            zoom.toolTip = "Zoom is unavailable while mirroring"
        }
        guard coordinator.lastChromeVisible != isChromeVisible else { return }
        coordinator.lastChromeVisible = isChromeVisible
        // The window shadow samples the content alpha; refresh it after the
        // frame has faded so it hugs the screen instead of the empty shell.
        window.invalidateShadow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak window] in
            window?.invalidateShadow()
        }
    }

    /// The toolbar lives in the titlebar permanently, but its glyphs only show
    /// while the chrome is revealed.
    private func setToolbarVisibility(_ host: NSHostingView<MirrorToolbarIcons>) {
        host.isHidden = !isChromeVisible
        host.alphaValue = isChromeVisible ? 1 : 0
    }

    /// Poll the pointer while the mirror is on screen. A tracking area would
    /// miss the native titlebar strip, so the window's top edge is checked in
    /// window coordinates instead; this also keeps the controls reachable when
    /// the pointer moves up from the phone screen.
    private func startTopHoverTracking(probe: HoverProbe, coordinator: Coordinator) {
        guard coordinator.topHoverTimer == nil else { return }
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak probe, weak coordinator] _ in
            MainActor.assumeIsolated {
                guard let probe, let coordinator,
                      let window = probe.window, window.isVisible else { return }
                let point = window.convertPoint(fromScreen: NSEvent.mouseLocation)
                let inside = point.x >= 0
                    && point.x <= window.frame.width
                    && point.y >= window.frame.height - Self.topRevealHeight
                guard inside != coordinator.lastTopHover else { return }
                coordinator.lastTopHover = inside
                withAnimation(.easeOut(duration: 0.18)) {
                    isChromeVisible = inside
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        coordinator.topHoverTimer = timer
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.topHoverTimer?.invalidate()
        coordinator.topHoverTimer = nil
    }

    /// AppKit owns the titlebar strip, so the controls have to live there to stay
    /// clickable. Re-install them whenever the hosting view is rebuilt.
    /// A controller can sit in the window's accessory list before the titlebar
    /// has laid it out; adding it that early leaves an empty strip. AppKit grows
    /// the window by the accessory height only once the install really takes.
    private func toolbarIsLaidOut(_ window: NSWindow, coordinator: Coordinator) -> Bool {
        guard let controller = coordinator.toolbarController,
              coordinator.toolbarWindow === window,
              window.titlebarAccessoryViewControllers.contains(where: { $0 === controller }) else {
            return false
        }
        if !coordinator.toolbarLaidOut {
            // AppKit grows the frame a moment after the accessory is attached,
            // so the first check can still see the old height. Keep retrying
            // until the window has really made room for the titlebar strip.
            coordinator.toolbarLaidOut = window.frame.height >= preferredHeight - 4
        }
        return coordinator.toolbarLaidOut
    }

    @discardableResult
    private func updateToolbar(_ window: NSWindow, coordinator: Coordinator) -> Bool {
        let icons = MirrorToolbarIcons(
            shortcutsOn: shortcutsOn,
            onHome: onHome,
            onToggleShortcuts: onToggleShortcuts
        )

        if let controller = coordinator.toolbarController,
           toolbarIsLaidOut(window, coordinator: coordinator),
           let host = controller.view as? NSHostingView<MirrorToolbarIcons> {
            host.rootView = icons
            setToolbarVisibility(host)
            return false
        }

        removeToolbar(coordinator: coordinator)
        let stale = window.titlebarAccessoryViewControllers.filter {
            $0.view.identifier?.rawValue == Self.toolbarIdentifier
        }
        for controller in stale {
            if let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 === controller }) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
        }

        let controller = NSTitlebarAccessoryViewController()
        let host = NSHostingView(rootView: icons)
        host.identifier = NSUserInterfaceItemIdentifier(Self.toolbarIdentifier)
        host.frame = NSRect(x: 0, y: 0, width: 90, height: 28)
        // Titlebar accessories only composite their SwiftUI content when the
        // hosted view is layer-backed.
        host.wantsLayer = true
        // A fully transparent host can be skipped by the titlebar compositor;
        // an imperceptible tint keeps the controls on top of the titlebar.
        host.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.01).cgColor
        controller.view = host
        controller.layoutAttribute = .trailing
        controller.fullScreenMinHeight = 0
        let heightBefore = window.frame.height
        window.addTitlebarAccessoryViewController(controller)
        coordinator.toolbarLaidOut = window.frame.height - heightBefore >= 20
        setToolbarVisibility(host)
        coordinator.toolbarController = controller
        coordinator.toolbarHost = host
        coordinator.toolbarWindow = window
        return true
    }

    private func removeToolbar(coordinator: Coordinator) {
        if let controller = coordinator.toolbarController,
           let window = coordinator.toolbarWindow ?? controller.view.window,
           let index = window.titlebarAccessoryViewControllers.firstIndex(where: { $0 === controller }) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        coordinator.toolbarController = nil
        coordinator.toolbarHost = nil
        coordinator.toolbarWindow = nil
        coordinator.toolbarLaidOut = false
    }
}

// MARK: - Titlebar toolbar


private struct MirrorToolbarIcons: View {
    let shortcutsOn: Bool
    let onHome: () -> Void
    let onToggleShortcuts: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onHome) {
                Image(systemName: "circle.grid.3x3.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .help("Go to the phone home screen")

            Button(action: onToggleShortcuts) {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(shortcutsOn ? Color.accentColor : .white.opacity(0.92))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .help(shortcutsOn ? "Hide on-screen shortcuts" : "Show on-screen shortcuts")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.94))
        .shadow(color: .black.opacity(0.30), radius: 1, y: 0.5)
        .padding(.trailing, 10)
        .frame(width: 90, height: 28, alignment: .trailing)
        .background(Color.clear)
    }
}
