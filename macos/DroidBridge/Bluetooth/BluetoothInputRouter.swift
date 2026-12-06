@preconcurrency import AppKit
import os

private let inputLog = Logger(subsystem: "com.jayanth.droidbridge", category: "input")

private struct UncheckedEvent: @unchecked Sendable {
    let value: NSEvent
}

/// Translates focused mirror-window keyboard and pointer events into HIDP
/// reports. A local event monitor is enough: input is captured only when the
/// mirror window is key, so no Accessibility permission is required.
@MainActor
final class BluetoothInputRouter {
    private let hid: BluetoothHIDController
    var focusedDeviceID: () -> String?
    var phoneWidth: (String) -> Int
    /// Shape of the phone panel, used to derive where the mirrored screen sits
    /// inside the window without relying on AppKit hit-testing.
    var phoneAspect: (String) -> CGFloat

    private var monitor: Any?
    private var pressedKeys: Set<UInt8> = []
    private var modifiers: UInt8 = 0
    private var leftButtonDown = false
    private var middleButtonDown = false
    private var rightBackDown = false
    private var residualX: CGFloat = 0
    private var residualY: CGFloat = 0
    private var lastDeviceID: String?
    private var lastTrace: CFAbsoluteTime = 0
    private var lastEntryTrace: CFAbsoluteTime = 0

    init(
        hid: BluetoothHIDController,
        focusedDeviceID: @escaping () -> String?,
        phoneWidth: @escaping (String) -> Int,
        phoneAspect: @escaping (String) -> CGFloat
    ) {
        self.hid = hid
        self.focusedDeviceID = focusedDeviceID
        self.phoneWidth = phoneWidth
        self.phoneAspect = phoneAspect
    }

    func install() {
        guard monitor == nil else { return }
        inputLog.notice("installing local monitor on \(Thread.isMainThread ? "main thread" : "background thread", privacy: .public)")
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged,
            .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else {
                inputLog.error("monitor fired with a released router")
                return event
            }
            let box = UncheckedEvent(value: event)
            let consumed = MainActor.assumeIsolated { self.handle(box.value) == nil }
            return consumed ? nil : event
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func release(deviceID: String? = nil) {
        guard let target = deviceID ?? lastDeviceID else { return }
        pressedKeys.removeAll()
        modifiers = 0
        leftButtonDown = false
        middleButtonDown = false
        rightBackDown = false
        residualX = 0
        residualY = 0
        hid.releaseAll(deviceID: target)
        if lastDeviceID == target { lastDeviceID = nil }
    }

    /// Rate-limited trace so a busy pointer cannot flood the log. Explains why
    /// an event was not turned into a report.
    /// Height of the native titlebar strip that must keep its own clicks.
    private static let titlebarBand: CGFloat = 36

    private func trace(_ message: String) {
        #if DEBUG
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastTrace >= 1.0 else { return }
        lastTrace = now
        inputLog.debug("\(message, privacy: .public)")
        #endif
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        // Proves whether the mirror window's events reach the app at all.
        #if DEBUG
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastEntryTrace >= 1.0 {
            lastEntryTrace = now
            inputLog.debug("event type=\(event.type.rawValue, privacy: .public) window=\(event.window != nil, privacy: .public)")
        }
        #endif
        guard let deviceID = focusedDeviceID(), hid.isConnected(deviceID: deviceID) else {
            trace("skipped \(event.type.rawValue): focused=\(focusedDeviceID() ?? "none")")
            return event
        }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            return handleKeyboard(event, deviceID: deviceID)
        case .scrollWheel:
            guard isOverStage(event, deviceID: deviceID) else { return event }
            lastDeviceID = deviceID
            sendMouse(deviceID: deviceID, wheel: Int8(clamping: Int(event.scrollingDeltaY.rounded())))
            return nil
        case .mouseMoved, .leftMouseDragged, .otherMouseDragged:
            let over = isOverStage(event, deviceID: deviceID)
            trace("pointer over=\(over) window=\(event.window != nil) stage=\(stageRect(deviceID, in: event.window?.contentView?.bounds.size ?? .zero))")
            guard over || leftButtonDown || middleButtonDown else { return event }
            lastDeviceID = deviceID
            sendPointerDelta(event, deviceID: deviceID)
            return nil
        case .leftMouseDown:
            guard isOverStage(event, deviceID: deviceID) else { return event }
            lastDeviceID = deviceID
            leftButtonDown = true
            sendPointerDelta(event, deviceID: deviceID)
            return nil
        case .leftMouseUp:
            guard leftButtonDown else { return event }
            leftButtonDown = false
            sendPointerDelta(event, deviceID: deviceID)
            return nil
        case .otherMouseDown:
            guard isOverStage(event, deviceID: deviceID) else { return event }
            lastDeviceID = deviceID
            middleButtonDown = true
            sendPointerDelta(event, deviceID: deviceID)
            return nil
        case .otherMouseUp:
            guard middleButtonDown else { return event }
            middleButtonDown = false
            sendPointerDelta(event, deviceID: deviceID)
            return nil
        case .rightMouseDown:
            guard isOverStage(event, deviceID: deviceID) else { return event }
            lastDeviceID = deviceID
            rightBackDown = true
            hid.sendNavigation(.back, to: deviceID)
            return nil
        case .rightMouseUp:
            guard rightBackDown else { return event }
            rightBackDown = false
            hid.sendConsumer(0, to: deviceID)
            return nil
        default:
            return event
        }
    }

    private func handleKeyboard(_ event: NSEvent, deviceID: String) -> NSEvent? {
        lastDeviceID = deviceID

        if event.type == .flagsChanged {
            modifiers = MacKeyMap.modifiers(from: event.modifierFlags)
            if event.keyCode == 57 {
                tapCapsLock(deviceID: deviceID)
            } else {
                sendKeyboard(deviceID: deviceID)
            }
            return nil
        }

        guard event.keyCode != 57 else {
            modifiers = MacKeyMap.modifiers(from: event.modifierFlags)
            sendKeyboard(deviceID: deviceID)
            return nil
        }
        guard !MacKeyMap.modifierKeyCodes.contains(event.keyCode) else { return nil }
        guard let usage = MacKeyMap.usages[event.keyCode] else { return event }

        if event.type == .keyDown {
            guard !event.isARepeat else { return nil }
            pressedKeys.insert(usage)
        } else {
            pressedKeys.remove(usage)
        }
        modifiers = MacKeyMap.modifiers(from: event.modifierFlags)
        sendKeyboard(deviceID: deviceID)
        return nil
    }

    private func sendKeyboard(deviceID: String) {
        _ = hid.sendKeyboard(
            KeyboardReport(modifiers: modifiers, keys: Array(pressedKeys).sorted()),
            to: deviceID
        )
    }

    private func tapCapsLock(deviceID: String) {
        modifiers = MacKeyMap.modifiers(from: NSEvent.modifierFlags)
        var keys = pressedKeys
        keys.insert(0x39)
        _ = hid.sendKeyboard(KeyboardReport(modifiers: modifiers, keys: Array(keys).sorted()), to: deviceID)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self else { return }
            var remaining = self.pressedKeys
            remaining.remove(0x39)
            self.modifiers = MacKeyMap.modifiers(from: NSEvent.modifierFlags)
            _ = self.hid.sendKeyboard(
                KeyboardReport(modifiers: self.modifiers, keys: Array(remaining).sorted()),
                to: deviceID
            )
        }
    }

    private func sendPointerDelta(_ event: NSEvent, deviceID: String) {
        // Use the displayed phone surface, not the whole window: the video is
        // letterboxed inside the window, so window width overstates it and
        // makes the pointer travel at roughly half speed.
        let contentSize = event.window?.contentView?.bounds.size ?? CGSize(width: 400, height: 840)
        let stageWidth = max(stageRect(deviceID, in: contentSize).width, 1)
        let width = max(phoneWidth(deviceID), 1)
        let scale = min(max(CGFloat(width) / stageWidth, 1.0), 6.0)
        residualX += event.deltaX * scale
        residualY += event.deltaY * scale

        let dx = Int8(clamping: Int(residualX.rounded()))
        let dy = Int8(clamping: Int(residualY.rounded()))
        if dx != 0 { residualX -= CGFloat(dx) }
        if dy != 0 { residualY -= CGFloat(dy) }
        var buttons: UInt8 = 0
        if leftButtonDown { buttons |= 0x01 }
        if middleButtonDown { buttons |= 0x04 }
        _ = hid.sendMouse(MouseReport(buttons: buttons, dx: dx, dy: dy), to: deviceID)
    }

    private func sendMouse(deviceID: String, wheel: Int8) {
        var buttons: UInt8 = 0
        if leftButtonDown { buttons |= 0x01 }
        if middleButtonDown { buttons |= 0x04 }
        _ = hid.sendMouse(MouseReport(buttons: buttons, wheel: wheel), to: deviceID)
    }

    /// The aspect-fit rect of the phone inside the mirror window. Computing it
    /// from the panel shape keeps pointer routing independent of whichever
    /// SwiftUI view happens to be on top at the cursor position.
    private func stageRect(_ deviceID: String, in size: CGSize) -> CGRect {
        let aspect = phoneAspect(deviceID)
        guard aspect > 0, size.width > 1, size.height > 1 else { return .zero }
        var width = size.width
        var height = width / aspect
        if height > size.height {
            height = size.height
            width = height * aspect
        }
        return CGRect(
            x: (size.width - width) / 2,
            y: (size.height - height) / 2,
            width: width,
            height: height
        )
    }

    private func isOverStage(_ event: NSEvent, deviceID: String) -> Bool {
        guard let window = event.window, let content = window.contentView else { return false }
        // The window is aspect-fitted, not inset-fitted, so the phone rect
        // computed below reaches into the native titlebar strip. AppKit owns
        // that strip (close, minimise, zoom and the mirror toolbar), and
        // consuming a click there sent it to the phone instead of the button.
        let windowPointInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        if windowPointInWindow.y >= window.frame.height - Self.titlebarBand {
            return false
        }
        // Use the pointer's screen position rather than event.locationInWindow:
        // synthetic events (and some trackpad deliveries) report a window point
        // in a different coordinate space, which made every pointer event look
        // like it was far outside the phone stage.
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let point = content.convert(windowPoint, from: nil)
        let rect = stageRect(deviceID, in: content.bounds.size).insetBy(dx: -2, dy: -2)
        return !rect.isEmpty && rect.contains(point)
    }
}
