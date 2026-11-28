import SwiftUI
import Observation
import AppKit

// MARK: - Domain Models

enum LinkState: String, Codable, Hashable {
    case connected
    case reconnecting
    case disconnected
    case idle

    var isConnected: Bool { self == .connected }

    var label: String {
        switch self {
        case .connected: "Connected"
        case .reconnecting: "Reconnecting"
        case .disconnected: "Disconnected"
        case .idle: "Idle"
        }
    }
}

enum StreamQuality: String, CaseIterable, Identifiable, Codable {
    case adaptive
    case fullHD60
    case fullHD30
    case hd60

    var id: String { rawValue }

    var label: String {
        switch self {
        case .adaptive: "Adaptive"
        case .fullHD60: "1080p / 60"
        case .fullHD30: "1080p / 30"
        case .hd60: "720p / 60"
        }
    }

    var detail: String {
        switch self {
        case .adaptive: "Adjusts to network conditions"
        case .fullHD60: "Sharpest motion · recommended"
        case .fullHD30: "Lower bandwidth"
        case .hd60: "Best for weak Wi-Fi"
        }
    }
}

struct DeviceSettings: Hashable, Codable {
    var streamQuality: StreamQuality = .fullHD60
    var audioEnabled: Bool = true
    var autoSyncClipboard: Bool = true
    var autoReconnect: Bool = true
    var keepAwake: Bool = true
    /// Draw the phone bezel and window border around the mirrored display.
    var showWindowFrame: Bool = true
    /// Show the back / home / recents shortcut bar over the mirrored display.
    var showShortcuts: Bool = false
}

struct PhoneDevice: Identifiable, Hashable {
    let id: String
    var name: String
    var modelName: String
    var androidVersion: String
    var batteryLevel: Int
    var wiFi: LinkState
    var bluetooth: LinkState
    var bluetoothAddress: String? = nil
    var settings: DeviceSettings = DeviceSettings()
    var lastClipboardSync: Date? = nil
    // Device facts the phone reports in its hello (all public Android values).
    var manufacturer: String = ""
    var screenWidth: Int = 0
    var screenHeight: Int = 0
    var densityDpi: Int = 0

    /// "1080 × 2400 · 420 dpi", or nil until the phone has reported its display.
    var displaySummary: String? {
        guard screenWidth > 0, screenHeight > 0 else { return nil }
        let shortSide = min(screenWidth, screenHeight)
        let longSide = max(screenWidth, screenHeight)
        return densityDpi > 0
            ? "\(shortSide) × \(longSide) · \(densityDpi) dpi"
            : "\(shortSide) × \(longSide)"
    }

    /// "SM-S928B · Android 15", the compact hardware line used in the hub.
    var hardwareSummary: String {
        let model = modelName.isEmpty ? "Android" : modelName
        return "\(model) · \(androidVersion)"
    }

    var connectionSummary: String {
        switch (wiFi, bluetooth) {
        case (.reconnecting, _): "Reconnecting Wi-Fi…"
        case (.disconnected, _): "Offline"
        case (.connected, .connected): "Wi-Fi + BT Connected"
        case (.connected, .idle): "Wi-Fi Ready · BT Idle"
        case (.connected, .reconnecting): "Wi-Fi Connected · BT Reconnecting"
        case (.connected, .disconnected): "Wi-Fi Connected · BT Off"
        default: "Wi-Fi \(wiFi.label) · BT \(bluetooth.label)"
        }
    }

    var needsAttention: Bool {
        wiFi == .reconnecting || wiFi == .disconnected || bluetooth == .reconnecting || bluetooth == .disconnected
    }
}

struct PairingSession: Identifiable, Hashable {
    let id: UUID
    let sessionID: UUID?
    let deviceID: String
    let deviceName: String
    let phoneModel: String
    let androidVersion: String
    let batteryLevel: Int
    let code: String

    init(
        sessionID: UUID? = nil,
        deviceID: String,
        deviceName: String,
        phoneModel: String = "",
        androidVersion: String = "",
        batteryLevel: Int = 0,
        code: String
    ) {
        self.id = sessionID ?? UUID()
        self.sessionID = sessionID
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.phoneModel = phoneModel
        self.androidVersion = androidVersion
        self.batteryLevel = batteryLevel
        self.code = code
    }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let symbol: String
}

// MARK: - App Model

@MainActor
@Observable
final class AppModel {
    var devices: [PhoneDevice] = []
    var selectedDeviceID: String?
    var isPairingPresented = false
    var pairing: PairingSession?
    var focusedDeviceID: String?
    var toast: ToastMessage?
    var isNetworkReady = false
    var isWaitingForPhone = false
    var isConfirmingPairing = false
    var networkError: String?
    var bluetoothPairingStatus: LinkState = .idle
    /// Set when the phone still lists this Mac as a bonded HID device but this
    /// process has no channels for it; input needs a fresh reconnect.
    var staleBluetoothDeviceID: String?
    var pendingMirrorOpenDeviceID: String?

    var isDemoMode: Bool { runsDemo }
    var macBluetoothName: String { bluetoothHID.localDeviceName }

    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var lanServer: LanServer?
    @ObservationIgnored private var clipboardTask: Task<Void, Never>?
    @ObservationIgnored private var pasteboardChangeCount = NSPasteboard.general.changeCount
    @ObservationIgnored private var lastAppliedRemoteClipboard: String?
    @ObservationIgnored private var lastSentClipboard: String?
    @ObservationIgnored private var autoOpenedMirror: Set<String> = []
    @ObservationIgnored private var streams: [String: MirrorStream] = [:]
    @ObservationIgnored private let runsDemo: Bool
    @ObservationIgnored private let bluetoothHID = BluetoothHIDController()
    @ObservationIgnored private lazy var inputRouter = BluetoothInputRouter(
        hid: bluetoothHID,
        focusedDeviceID: { [weak self] in self?.focusedDeviceID },
        phoneWidth: { [weak self] deviceID in self?.streams[deviceID]?.width ?? 1080 },
        phoneAspect: { [weak self] deviceID in self?.displayAspect(for: deviceID) ?? 9.0 / 19.5 }
    )

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        #if DEBUG
        runsDemo = arguments.contains("--demo-hub")
            || arguments.contains("--demo-settings")
            || arguments.contains("--demo-pairing")
            || arguments.contains("--demo-error")
            || arguments.contains("--demo-mirror")

        if arguments.contains("--demo-hub") || arguments.contains("--demo-settings") {
            devices = Self.catalogue.map { device in
                var connected = device
                connected.wiFi = .connected
                connected.bluetooth = .connected
                return connected
            }
            selectedDeviceID = devices.first?.id
        } else if arguments.contains("--demo-pairing") {
            beginPairing()
        } else if arguments.contains("--demo-error") {
            var device = Self.catalogue[0]
            device.wiFi = .reconnecting
            device.bluetooth = .connected
            devices = [device]
            selectedDeviceID = device.id
        }
        #else
        runsDemo = false
        #endif

        if !runsDemo {
            startNetwork()
            startClipboardPoller()
        }
        configureBluetooth()
    }

    // MARK: Network

    private func startNetwork() {
        do {
            let server = try LanServer()
            server.eventHandler = { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handle(event)
                }
            }
            lanServer = server
            server.start()
        } catch {
            networkError = error.localizedDescription
            showToast("LAN server failed: \(error.localizedDescription)", symbol: "wifi.exclamationmark")
        }
    }

    private func configureBluetooth() {
        bluetoothHID.onConnectionChanged = { [weak self] deviceID, connected in
            Task { @MainActor [weak self] in
                self?.handleHIDConnection(deviceID: deviceID, connected: connected)
            }
        }
        bluetoothHID.onAddressBound = { [weak self] deviceID, address in
            Task { @MainActor [weak self] in
                self?.handleHIDBinding(deviceID: deviceID, address: address)
            }
        }
        bluetoothHID.onAvailabilityChanged = { [weak self] available, message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !available {
                    self.bluetoothPairingStatus = .disconnected
                    if let message { self.showToast(message, symbol: "keyboard.badge.exclamationmark") }
                }
            }
        }
        if !runsDemo {
            inputRouter.install()
            // Keep the HID server published so a reconnect from the phone lands
            // on a listening service even before a mirror session starts.
            bluetoothHID.start()
            verifySavedBluetoothLinks()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Termination will not wait for an async hop; unpublish the HID
            // service synchronously so bluetoothd releases the L2CAP PSMs.
            MainActor.assumeIsolated {
                self?.inputRouter.uninstall()
                self?.bluetoothHID.shutdown()
            }
        }
    }

    private func handleHIDConnection(deviceID: String, connected: Bool) {
        guard let index = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        let name = devices[index].name
        if connected, staleBluetoothDeviceID == deviceID { staleBluetoothDeviceID = nil }
        if connected {
            devices[index].bluetooth = .connected
            devices[index].bluetoothAddress = bluetoothHID.address(for: deviceID)
            bluetoothPairingStatus = .connected
            showToast("Keyboard & mouse connected to \(name)", symbol: "keyboard.fill")
        } else {
            devices[index].bluetooth = .reconnecting
            inputRouter.release(deviceID: deviceID)
            showToast("Bluetooth HID disconnected from \(name)", symbol: "keyboard.badge.exclamationmark")
        }
    }

    private func handleHIDBinding(deviceID: String, address: String) {
        if let index = devices.firstIndex(where: { $0.id == deviceID }) {
            devices[index].bluetoothAddress = address
            devices[index].bluetooth = .connected
            bluetoothPairingStatus = .connected
            showToast("\(devices[index].name) bonded for keyboard & mouse", symbol: "checkmark.seal.fill")
        } else {
            bluetoothPairingStatus = .connected
        }
    }

    func mirrorStream(for deviceID: String) -> MirrorStream {
        if let stream = streams[deviceID] { return stream }
        let stream = MirrorStream { [weak self] in
            self?.lanServer?.requestKeyframe(deviceID: deviceID)
        }
        streams[deviceID] = stream
        return stream
    }

    private func handle(_ event: LanServerEvent) {
        switch event {
        case .ready(let port):
            isNetworkReady = true
            networkError = nil
            print("DroidBridge LAN ready on port \(port)")

        case .pairing(let request):
            let formatted = SHA256Fingerprint.displayDigits(request.code)
            let session = PairingSession(
                sessionID: request.id,
                deviceID: request.deviceID,
                deviceName: request.name,
                phoneModel: request.model,
                androidVersion: request.osVersion,
                batteryLevel: request.battery,
                code: formatted
            )
            pairing = session
            isWaitingForPhone = false
            isConfirmingPairing = false
            isPairingPresented = true
            bluetoothPairingStatus = .reconnecting
            bluetoothHID.beginPairing(deviceID: request.deviceID)

        case .pairingEnded(let sessionID):
            guard pairing?.sessionID == sessionID else { return }
            pairing = nil
            isWaitingForPhone = false
            isConfirmingPairing = false
            isPairingPresented = false
            bluetoothHID.endPairing()
            bluetoothPairingStatus = .idle

        case .connected(let peer):
            var device = PhoneDevice(
                id: peer.deviceID,
                name: peer.name,
                modelName: peer.model,
                androidVersion: peer.osVersion,
                batteryLevel: peer.battery > 0 ? peer.battery : 100,
                wiFi: .connected,
                bluetooth: bluetoothHID.isConnected(deviceID: peer.deviceID) ? .connected : .idle,
                bluetoothAddress: bluetoothHID.address(for: peer.deviceID),
                manufacturer: peer.manufacturer ?? "",
                screenWidth: peer.screenWidth ?? 0,
                screenHeight: peer.screenHeight ?? 0,
                densityDpi: peer.densityDpi ?? 0
            )
            if let index = devices.firstIndex(where: { $0.id == peer.deviceID }) {
                device.settings = devices[index].settings
                if devices[index].bluetooth == .connected && device.bluetooth != .connected {
                    device.bluetooth = .reconnecting
                }
                devices[index] = device
            } else {
                devices.append(device)
            }
            selectedDeviceID = peer.deviceID
            if pairing?.sessionID == peer.sessionID {
                pairing = nil
                isPairingPresented = false
                bluetoothHID.endPairing()
            }
            isWaitingForPhone = false
            isConfirmingPairing = false
            showToast("\(peer.name) connected over Wi-Fi", symbol: "wifi")

        case .video(let deviceID, let payload):
            if let index = devices.firstIndex(where: { $0.id == deviceID }) {
                devices[index].wiFi = .connected
            }
            let stream = mirrorStream(for: deviceID)
            stream.enqueue(payload)
            // A phone-initiated mirror session opens its window once per session.
            if stream.hasVideo,
               !autoOpenedMirror.contains(deviceID),
               pendingMirrorOpenDeviceID == nil {
                autoOpenedMirror.insert(deviceID)
                pendingMirrorOpenDeviceID = deviceID
            }

        case .clipboard(let deviceID, let text):
            applyClipboard(text, from: deviceID)

        case .fileSent(let deviceID, let name):
            let phone = device(withID: deviceID)?.name ?? "your phone"
            showToast("Saved \(name) to \(phone)'s Downloads", symbol: "arrow.down.doc.fill")

        case .mirrorStopped(let deviceID):
            autoOpenedMirror.remove(deviceID)
            streams[deviceID]?.markStopped()
            inputRouter.release(deviceID: deviceID)
            if focusedDeviceID == deviceID {
                focusedDeviceID = nil
            }
            if let name = device(withID: deviceID)?.name {
                showToast("Screen mirroring stopped on \(name)", symbol: "stop.circle")
            }

        case .disconnected(let deviceID, let reason):
            guard let index = devices.firstIndex(where: { $0.id == deviceID }) else { return }
            devices[index].wiFi = .reconnecting
            // Keep the mirror window: the session reconnects and the phone keeps
            // streaming. Only an explicit stop closes it.
            inputRouter.release(deviceID: deviceID)
            if focusedDeviceID == deviceID {
                focusedDeviceID = nil
            }
            showToast("Wi-Fi dropped: \(reason)", symbol: "wifi.exclamationmark")

        case .failed(let message):
            networkError = message
            isNetworkReady = false
            showToast("LAN server error: \(message)", symbol: "wifi.exclamationmark")
        }
    }

    var selectedDevice: PhoneDevice? {
        guard let selectedDeviceID else { return nil }
        return devices.first { $0.id == selectedDeviceID }
    }

    func device(withID id: String) -> PhoneDevice? {
        devices.first { $0.id == id }
    }

    // MARK: Pairing

    func beginPairing() {
        if runsDemo {
            beginDemoPairing()
            return
        }
        isWaitingForPhone = true
        isConfirmingPairing = false
        pairing = nil
        isPairingPresented = true
    }

    private func beginDemoPairing() {
        let pairedIDs = Set(devices.map(\.id))
        let candidate = Self.catalogue.first { !pairedIDs.contains($0.id) }
            ?? Self.catalogue[0]
        let digits = String(format: "%06d", Int.random(in: 0...999_999))
        let formatted = "\(digits.prefix(3)) \(digits.suffix(3))"
        pairing = PairingSession(
            deviceID: candidate.id,
            deviceName: candidate.name,
            phoneModel: candidate.modelName,
            androidVersion: candidate.androidVersion,
            batteryLevel: candidate.batteryLevel,
            code: formatted
        )
        isWaitingForPhone = false
        isConfirmingPairing = false
        isPairingPresented = true
    }

    func cancelPairing() {
        if let sessionID = pairing?.sessionID {
            lanServer?.cancelPairing(sessionID: sessionID)
        }
        bluetoothHID.endPairing()
        bluetoothPairingStatus = .idle
        isPairingPresented = false
        pairing = nil
        isWaitingForPhone = false
        isConfirmingPairing = false
    }

    func confirmPairing() {
        guard let pairing else { return }
        if let sessionID = pairing.sessionID {
            isConfirmingPairing = true
            lanServer?.confirmPairing(sessionID: sessionID)
            return
        }

        var newDevice = Self.catalogue.first { $0.id == pairing.deviceID } ?? Self.catalogue[0]
        newDevice.wiFi = .connected
        newDevice.bluetooth = .connected

        if let index = devices.firstIndex(where: { $0.id == newDevice.id }) {
            devices[index] = newDevice
        } else {
            devices.append(newDevice)
        }
        selectedDeviceID = newDevice.id
        self.pairing = nil
        isPairingPresented = false
        showToast("\(newDevice.name) paired over Wi-Fi and Bluetooth", symbol: "checkmark.seal.fill")
    }

    // MARK: Session actions

    /// The phone panel's shape, from the resolution it reported, so the mirror
    /// window and pointer routing agree on where the screen is.
    func displayAspect(for deviceID: String) -> CGFloat {
        if let device = device(withID: deviceID), device.screenWidth > 0, device.screenHeight > 0 {
            return CGFloat(device.screenWidth) / CGFloat(device.screenHeight)
        }
        return streams[deviceID]?.aspectRatio ?? 9.0 / 19.5
    }

    func displayHeight(for deviceID: String) -> CGFloat {
        guard let device = device(withID: deviceID), device.screenHeight > 0 else { return 840 }
        let dpi = device.densityDpi > 0 ? CGFloat(device.densityDpi) : 420
        return min(980, max(560, CGFloat(device.screenHeight) / dpi * 155))
    }

    /// Android keeps the HID bond after a Mac app restart, so the phone can look
    /// connected while this process has no L2CAP channels and every report is
    /// dropped. Drop the stale link and tell the user to reconnect it.
    private func verifyBluetoothLink(deviceID: String, address: String? = nil) {
        guard !runsDemo, let address = address ?? bluetoothHID.address(for: deviceID) else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self else { return }
            self.evaluateBluetoothLink(deviceID: deviceID, address: address)
        }
    }

    private func verifySavedBluetoothLinks() {
        guard !runsDemo else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self else { return }
            for (deviceID, address) in self.bluetoothHID.bindings {
                self.evaluateBluetoothLink(deviceID: deviceID, address: address)
            }
        }
    }

    private func evaluateBluetoothLink(deviceID: String, address: String) {
        if bluetoothHID.isConnected(deviceID: deviceID) {
            if staleBluetoothDeviceID == deviceID { staleBluetoothDeviceID = nil }
            return
        }
        guard bluetoothHID.isHostLinked(address: address) else { return }
        // No channels but the link is up: reports would be dropped. Drop the
        // link so the phone stops treating this Mac as an active HID device.
        bluetoothHID.dropStaleLink(address: address)
        staleBluetoothDeviceID = deviceID
        let name = device(withID: deviceID)?.name ?? "the phone"
        showToast(
            "\(name) still lists \(macBluetoothName) as connected. Disconnect it in Android Bluetooth settings, then connect again.",
            symbol: "keyboard.badge.exclamationmark"
        )
    }

    func startMirroring(deviceID: String) {
        guard let device = device(withID: deviceID) else { return }
        bluetoothHID.start()
        verifyBluetoothLink(deviceID: deviceID)
        if focusedDeviceID != deviceID { inputRouter.release() }
        focusedDeviceID = deviceID
        lanServer?.setKeepAwake(deviceID: deviceID, enabled: device.settings.keepAwake)
        showToast("Mirroring session opened for \(device.name)", symbol: "play.rectangle.fill")
    }

    func stopMirroring(deviceID: String) {
        lanServer?.stopMirroring(deviceID: deviceID)
        inputRouter.release(deviceID: deviceID)
        if focusedDeviceID == deviceID {
            focusedDeviceID = nil
        }
    }

    func focus(deviceID: String) {
        guard focusedDeviceID != deviceID else { return }
        inputRouter.release()
        focusedDeviceID = deviceID
    }

    func clearFocus(deviceID: String) {
        guard focusedDeviceID == deviceID else { return }
        inputRouter.release(deviceID: deviceID)
        focusedDeviceID = nil
    }

    func beginBluetoothSetup(deviceID: String) {
        guard let device = device(withID: deviceID) else { return }
        bluetoothPairingStatus = .reconnecting
        bluetoothHID.beginPairing(deviceID: deviceID)
        showToast("Pair \(macBluetoothName) in Android Bluetooth Settings", symbol: "keyboard")
        if device.bluetoothAddress != nil {
            update(deviceID) { $0.bluetooth = .reconnecting }
        }
    }

    func sendNavigation(_ navigation: HIDNavigation, to deviceID: String) {
        guard bluetoothHID.isConnected(deviceID: deviceID) else {
            showToast("Pair Bluetooth HID to use phone navigation", symbol: "keyboard.badge.exclamationmark")
            return
        }
        bluetoothHID.sendNavigation(navigation, to: deviceID)
    }

    func setStreamQuality(deviceID: String, quality: StreamQuality) {
        update(deviceID) { $0.settings.streamQuality = quality }
    }

    func setAudio(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.audioEnabled = enabled }
        showToast(enabled ? "Playback audio on" : "Playback audio muted", symbol: enabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
    }

    func setAutoSync(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.autoSyncClipboard = enabled }
    }

    func setAutoReconnect(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.autoReconnect = enabled }
    }

    func setWindowFrame(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.showWindowFrame = enabled }
        showToast(
            enabled ? "Phone frame shown around the mirror" : "Phone frame hidden for an edge-to-edge mirror",
            symbol: enabled ? "rectangle.inset.filled" : "rectangle"
        )
    }

    func setShortcuts(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.showShortcuts = enabled }
    }

    func setKeepAwake(deviceID: String, enabled: Bool) {
        update(deviceID) { $0.settings.keepAwake = enabled }
        lanServer?.setKeepAwake(deviceID: deviceID, enabled: enabled)
        showToast(
            enabled ? "Phone screen stays awake while mirroring" : "Phone may sleep while mirroring",
            symbol: enabled ? "sun.max.fill" : "moon.zzz.fill"
        )
    }

    func syncClipboard(deviceID: String) {
        guard let device = device(withID: deviceID) else { return }
        guard device.wiFi == .connected else {
            showToast("\(device.name) is offline", symbol: "wifi.exclamationmark")
            return
        }
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            lastSentClipboard = text
            lanServer?.sendClipboard(text: text, deviceID: deviceID)
            update(deviceID) { $0.lastClipboardSync = Date() }
            showToast("Clipboard sent to \(device.name)", symbol: "doc.on.clipboard.fill")
        } else {
            lanServer?.requestClipboard(deviceID: deviceID)
            showToast("Requested clipboard from \(device.name)", symbol: "doc.on.clipboard")
        }
    }

    func sendFile(deviceID: String, url: URL) {
        guard let device = device(withID: deviceID) else { return }
        guard device.wiFi == .connected else {
            showToast("\(device.name) is offline", symbol: "wifi.exclamationmark")
            return
        }
        let name = url.lastPathComponent
        showToast("Sending \(name) to \(device.name)…", symbol: "arrow.up.doc.fill")
        Task { [weak self] in
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: url)
            }.value
            guard let self else { return }
            guard let data else {
                self.showToast("Could not read \(name)", symbol: "exclamationmark.triangle.fill")
                return
            }
            self.lanServer?.sendFile(deviceID: deviceID, name: name, data: data)
        }
    }

    private func startClipboardPoller() {
        clipboardTask?.cancel()
        clipboardTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.2))
                guard let self, !Task.isCancelled else { return }
                self.pollLocalClipboard()
            }
        }
    }

    private func pollLocalClipboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != pasteboardChangeCount else { return }
        pasteboardChangeCount = pasteboard.changeCount
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        guard text != lastAppliedRemoteClipboard, text != lastSentClipboard else { return }
        let targets = devices.filter { $0.wiFi == .connected && $0.settings.autoSyncClipboard }
        guard !targets.isEmpty else { return }
        lastSentClipboard = text
        for device in targets {
            lanServer?.sendClipboard(text: text, deviceID: device.id)
            update(device.id) { $0.lastClipboardSync = Date() }
        }
    }

    private func applyClipboard(_ text: String, from deviceID: String) {
        guard !text.isEmpty, text != lastSentClipboard else { return }
        let name = device(withID: deviceID)?.name ?? "your phone"
        lastAppliedRemoteClipboard = text
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboardChangeCount = pasteboard.changeCount
        update(deviceID) { $0.lastClipboardSync = Date() }
        showToast("Clipboard received from \(name)", symbol: "doc.on.clipboard.fill")
    }

    func simulateWiFiDrop(deviceID: String) {
        update(deviceID) { $0.wiFi = .reconnecting }
        showToast("Simulated Wi-Fi drop", symbol: "wifi.exclamationmark")
    }

    func simulateBluetoothDrop(deviceID: String) {
        update(deviceID) { $0.bluetooth = .reconnecting }
        showToast("Simulated Bluetooth HID drop", symbol: "keyboard.badge.exclamationmark")
    }

    func reconnect(deviceID: String) {
        if runsDemo {
            update(deviceID) {
                $0.wiFi = .connected
                $0.bluetooth = .connected
            }
            showToast("Reconnected securely", symbol: "wifi")
            return
        }
        guard let device = device(withID: deviceID) else { return }
        bluetoothHID.start()
        if device.bluetoothAddress != nil {
            update(deviceID) { $0.bluetooth = .reconnecting }
        }
        showToast("Waiting for \(device.name) to reconnect", symbol: "arrow.clockwise")
    }

    func disconnect(deviceID: String) {
        lanServer?.disconnect(deviceID: deviceID)
        inputRouter.release(deviceID: deviceID)
        if bluetoothHID.pairingDeviceID == deviceID {
            bluetoothHID.endPairing()
            bluetoothPairingStatus = .idle
        }
        guard let index = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        let removed = devices.remove(at: index)
        if selectedDeviceID == deviceID {
            selectedDeviceID = devices.first?.id
        }
        if focusedDeviceID == deviceID {
            focusedDeviceID = nil
        }
        showToast("Disconnected from \(removed.name)", symbol: "xmark.circle.fill")
    }

    func resetDemo() {
        devices = []
        selectedDeviceID = nil
        focusedDeviceID = nil
        pairing = nil
        isPairingPresented = false
        showToast("Demo data reset", symbol: "arrow.counterclockwise")
    }

    // MARK: Helpers

    func showToast(_ message: String, symbol: String = "checkmark.circle.fill") {
        toast = ToastMessage(message: message, symbol: symbol)
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    private func update(_ deviceID: String, _ mutation: (inout PhoneDevice) -> Void) {
        guard let index = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        mutation(&devices[index])
    }

    // MARK: Mock catalogue

    private static let catalogue: [PhoneDevice] = [
        PhoneDevice(
            id: "galaxy-s24-ultra",
            name: "Galaxy S24 Ultra",
            modelName: "SM-S928B",
            androidVersion: "Android 15",
            batteryLevel: 84,
            wiFi: .connected,
            bluetooth: .connected,
            manufacturer: "Samsung",
            screenWidth: 1440,
            screenHeight: 3120,
            densityDpi: 505
        ),
        PhoneDevice(
            id: "oneplus-nord",
            name: "OnePlus Nord",
            modelName: "AC2001",
            androidVersion: "Android 12",
            batteryLevel: 68,
            wiFi: .connected,
            bluetooth: .connected,
            manufacturer: "OnePlus",
            screenWidth: 1080,
            screenHeight: 2400,
            densityDpi: 410
        ),
        PhoneDevice(
            id: "pixel-9-pro",
            name: "Pixel 9 Pro",
            modelName: "GR83Y",
            androidVersion: "Android 16",
            batteryLevel: 91,
            wiFi: .connected,
            bluetooth: .idle,
            manufacturer: "Google",
            screenWidth: 1280,
            screenHeight: 2856,
            densityDpi: 495
        )
    ]
}
