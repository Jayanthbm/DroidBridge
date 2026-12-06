import Foundation
import Network
import IOBluetooth
import Security
import Darwin
import os

struct PairingRequest: Identifiable, Sendable {
    let id: UUID
    let deviceID: String
    let name: String
    let model: String
    let platform: String
    let osVersion: String
    let battery: Int
    let code: String
    let fingerprint: String
}

struct ConnectedPeer: Sendable {
    let sessionID: UUID
    let deviceID: String
    let name: String
    let model: String
    let osVersion: String
    let battery: Int
    let fingerprint: String
    let manufacturer: String?
    let screenWidth: Int?
    let screenHeight: Int?
    let densityDpi: Int?
}

enum LanServerEvent: Sendable {
    case ready(port: UInt16)
    case pairing(PairingRequest)
    case pairingEnded(UUID)
    case connected(ConnectedPeer)
    case disconnected(deviceID: String, reason: String)
    case video(deviceID: String, payload: Data)
    case mirrorStopped(deviceID: String)
    /// The phone reports no capture running. Only used to reconcile a stream
    /// that was live, never to close a window that is still waiting for frames.
    case mirrorIdle(deviceID: String)
    /// The phone's screen-capture prompt was declined or dismissed.
    case mirrorDeclined(deviceID: String)
    case clipboard(deviceID: String, text: String)
    case fileSent(deviceID: String, name: String)
    case failed(String)
}

private final class FingerprintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    func setIfEmpty(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        if stored == nil { stored = value }
    }

    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@MainActor
final class LanServer {
    private static let logger = Logger(subsystem: "com.jayanth.droidbridge", category: "session")

    let identity: MacIdentity
    var eventHandler: ((LanServerEvent) -> Void)?
    private(set) var port: UInt16?

    private let queue = DispatchQueue(label: "com.jayanth.droidbridge.lan", qos: .userInitiated)
    private let trust: PeerTrustStore
    private var listener: NWListener?
    private var sessions: [UUID: PeerSession] = [:]
    private let autoConfirmPairing: Bool

    init(trust: PeerTrustStore = PeerTrustStore()) throws {
        self.trust = trust
        self.identity = try MacIdentityStore.loadOrCreate()
        self.autoConfirmPairing = ProcessInfo.processInfo.arguments.contains("--auto-pair")
    }

    func start() {
        startAdvertising()
    }

    /// Advertising is the Mac's "open for business" signal: a phone that is
    /// idle only dials in while this service is present, so withdrawing it is
    /// what makes Disconnect stick, and publishing it again is what Reconnect
    /// on the Mac does.
    func startAdvertising() {
        guard listener == nil else { return }
        do {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
            guard let localIdentity = identity.networkIdentity else {
                eventHandler?(.failed("Could not create the Mac TLS identity."))
                return
            }
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, localIdentity)
            sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, true)
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { @Sendable _, _, complete in
                // Peer certificates are pinned at the application layer after
                // HELLO, because first-time pairing starts with no pin.
                complete(true)
            }, queue)

            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.connectionTimeout = 10
            let parameters = NWParameters(tls: tls, tcp: tcp)
            parameters.includePeerToPeer = true
            parameters.allowLocalEndpointReuse = true

            let listener = try NWListener(using: parameters)
            listener.service = NWListener.Service(
                name: "DroidBridge",
                type: "_droidbridge._tcp"
            )
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.handleListenerState(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            eventHandler?(.failed(error.localizedDescription))
        }
    }

    func stop() {
        stopAdvertising()
        for session in sessions.values {
            session.connection.cancel()
        }
        sessions.removeAll()
    }

    func stopAdvertising() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    var isAdvertising: Bool { listener != nil }

    func confirmPairing(sessionID: UUID) {
        guard let session = sessions[sessionID], !session.connected else { return }
        guard !session.localConfirmed else { return }
        session.localConfirmed = true
        sendControl("pair_confirm", deviceID: identity.deviceID, to: session)
        if session.remoteConfirmed {
            finishPairing(session)
        }
    }

    func cancelPairing(sessionID: UUID) {
        guard let session = sessions[sessionID] else { return }
        sendControl("pair_cancel", to: session)
        eventHandler?(.pairingEnded(sessionID))
        drop(session, reason: "Pairing cancelled")
    }

    func disconnect(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        session.closing = true
        // Withdraw the service before telling the phone, so an idle phone does
        // not immediately find us again and undo the disconnect.
        if sessions.count <= 1 {
            stopAdvertising()
        }
        // Let the phone consume the control frame and close its side cleanly.
        // Cancelling the server connection immediately can deliver EOF first,
        // which makes the phone treat a deliberate disconnect as a network
        // drop and reconnect automatically.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard let self, let session = self.sessions[session.id], session.closing else { return }
            self.sendControl("disconnect", to: session)
            try? await Task.sleep(for: .seconds(2))
            guard let live = self.sessions[session.id], live.closing else { return }
            self.drop(live, reason: "Disconnected from Mac")
        }
    }

    /// Reopens the Mac to a phone that gave up on the socket. The phone dials
    /// back on its own once it sees the service again, so this needs no
    /// notification and no pairing.
    func reopenForReconnect() {
        startAdvertising()
    }

    /// Asks a still-connected phone to drop its half-dead socket and dial in
    /// again immediately instead of waiting for the heartbeat to time out.
    func requestReconnect(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("reconnect", to: session)
    }

    func waitForPairingDevice() {
        // The laptop is advertised continuously; opening the pairing sheet is UI-only.
    }

    func requestKeyframe(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("keyframe", to: session)
    }

    func stopMirroring(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("stop_mirror", to: session)
    }

    /// Android requires the person holding the phone to grant screen capture,
    /// so this only raises a prompt there; the phone still owns the start.
    func requestMirroring(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("start_mirror", to: session)
    }

    var hasSession: Bool { !sessions.isEmpty }

    // MARK: Clipboard & files

    func sendClipboard(text: String, deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }), session.connected else { return }
        guard let data = try? WireCodec.clipboardFrame(text: text, origin: identity.deviceID) else { return }
        send(data, to: session)
    }

    func requestClipboard(deviceID: String) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("clipboard_request", to: session)
    }

    func setKeepAwake(deviceID: String, enabled: Bool) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("keep_awake", value: enabled ? "on" : "off", to: session)
    }

    func setScreenOff(deviceID: String, enabled: Bool) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }) else { return }
        sendControl("screen_off", value: enabled ? "on" : "off", to: session)
    }

    func sendFile(deviceID: String, name: String, data: Data) {
        guard let session = sessions.values.first(where: { $0.deviceID == deviceID }), session.connected else { return }
        let identifier = UUID().uuidString
        let total = Int64(data.count)
        Task { @MainActor [weak self] in
            guard let self else { return }
            var offset = 0
            repeat {
                let end = min(offset + 64 * 1024, data.count)
                let chunk = data.subdata(in: offset..<end)
                let meta = WireFileMeta(id: identifier, name: name, size: total, offset: Int64(offset))
                guard let frame = try? WireCodec.fileFrame(meta: meta, chunk: chunk) else { return }
                self.send(frame, to: session)
                offset = end
                await Task.yield()
            } while offset < data.count
            self.eventHandler?(.fileSent(deviceID: deviceID, name: name))
        }
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            if let port = listener?.port?.rawValue {
                self.port = port
                eventHandler?(.ready(port: port))
            }
        case .failed(let error):
            eventHandler?(.failed(error.localizedDescription))
        case .cancelled:
            port = nil
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        let session = PeerSession(connection: connection)
        sessions[session.id] = session
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.handleReady(sessionID: session.id)
                case .failed(let error):
                    self.drop(sessionID: session.id, reason: error.localizedDescription)
                case .cancelled:
                    self.drop(sessionID: session.id, reason: "Connection closed")
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func handleReady(sessionID: UUID) {
        guard let session = sessions[sessionID] else { return }
        guard let tlsMetadata = session.connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            drop(session, reason: "TLS metadata unavailable")
            return
        }

        let box = FingerprintBox()
        _ = sec_protocol_metadata_access_peer_certificate_chain(tlsMetadata.securityProtocolMetadata) { certificate in
            let cert = sec_certificate_copy_ref(certificate).takeRetainedValue()
            let data = SecCertificateCopyData(cert) as Data
            box.setIfEmpty(SHA256Fingerprint.hex(data))
        }
        guard let fingerprint = box.value else {
            drop(session, reason: "The phone did not present a client certificate")
            return
        }

        session.peerFingerprint = fingerprint
        let trusted = trust.isTrusted(fingerprint: fingerprint)
        do {
            try sendHello(to: session, paired: trusted)
        } catch {
            drop(session, reason: error.localizedDescription)
            return
        }
        receiveNext(sessionID: session.id)
    }

    private func sendHello(to session: PeerSession, paired: Bool) throws {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let hello = WireHello(
            deviceID: identity.deviceID,
            name: identity.displayName,
            model: macModelName(),
            platform: "macos",
            fingerprint: identity.fingerprint,
            paired: paired,
            battery: nil,
            osVersion: "macOS \(os.majorVersion).\(os.minorVersion)",
            bluetoothAddress: IOBluetoothHostController.default()?.addressAsString()
        )
        let data = try WireCodec.frame(type: .hello, message: hello)
        send(data, to: session)
    }

    private func receiveNext(sessionID: UUID) {
        guard let session = sessions[sessionID] else { return }
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, let session = self.sessions[sessionID] else { return }
                if let data, !data.isEmpty {
                    do {
                        let frames = try session.decoder.append(data)
                        for frame in frames {
                            self.handle(frame: frame, session: session)
                        }
                    } catch {
                        self.drop(session, reason: error.localizedDescription)
                        return
                    }
                }
                if let error {
                    self.drop(session, reason: error.localizedDescription)
                    return
                }
                if isComplete {
                    self.drop(session, reason: "The phone closed the session")
                    return
                }
                self.receiveNext(sessionID: sessionID)
            }
        }
    }

    private func handle(frame: WireFrame, session: PeerSession) {
        do {
            switch frame.type {
            case .hello:
                let hello = try WireCodec.decode(WireHello.self, from: frame.payload)
                try handleHello(hello, session: session)
            case .control:
                let control = try WireCodec.decode(WireControl.self, from: frame.payload)
                try handleControl(control, session: session)
            case .ping:
                // Echo the heartbeat payload so the peer can measure liveness.
                send(WireCodec.frame(type: .ping, payload: frame.payload), to: session)
            case .video:
                guard session.connected, let deviceID = session.deviceID else { return }
                eventHandler?(.video(deviceID: deviceID, payload: frame.payload))
            case .clipboard:
                guard session.connected, let deviceID = session.deviceID else { return }
                guard let message = try? WireCodec.decode(WireClipboard.self, from: frame.payload) else {
                    Self.logger.error("Ignoring malformed clipboard frame")
                    return
                }
                eventHandler?(.clipboard(deviceID: deviceID, text: message.text))
            case .audio, .file:
                // Files travel Mac → phone only; inbound audio is not implemented yet.
                break
            }
        } catch {
            drop(session, reason: error.localizedDescription)
        }
    }

    private func handleHello(_ hello: WireHello, session: PeerSession) throws {
        guard hello.protocolVersion == 2 else {
            throw WireProtocolError.invalidJSON
        }
        guard hello.fingerprint == session.peerFingerprint else {
            throw WireProtocolError.invalidJSON
        }
        session.peerHello = hello
        session.deviceID = hello.deviceID

        let trusted = trust.isTrusted(fingerprint: hello.fingerprint)
        if trusted && hello.paired {
            if !session.connected {
                completeConnection(session, hello: hello, storePin: false)
            }
        } else {
            beginPairing(session, hello: hello)
        }
    }

    private func beginPairing(_ session: PeerSession, hello: WireHello) {
        guard session.pairCode == nil, !session.connected else { return }
        guard let peerFingerprint = session.peerFingerprint else { return }
        let code = SHA256Fingerprint.pairingCode(local: identity.fingerprint, peer: peerFingerprint)
        session.pairCode = code
        let request = PairingRequest(
            id: session.id,
            deviceID: hello.deviceID,
            name: hello.name,
            model: hello.model,
            platform: hello.platform,
            osVersion: hello.osVersion ?? "Android",
            battery: hello.battery ?? 0,
            code: code,
            fingerprint: hello.fingerprint
        )
        eventHandler?(.pairing(request))
        session.localConfirmed = false
        session.remoteConfirmed = false

        if autoConfirmPairing {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                self?.confirmPairing(sessionID: session.id)
            }
        }
    }

    private func handleControl(_ control: WireControl, session: PeerSession) throws {
        // The periodic mirror state would flood the log; everything else is rare
        // enough to be worth a line.
        if control.action != "mirror_state" {
            Self.logger.notice("Control \(control.action, privacy: .public)")
        }
        switch control.action {
        case "pair_confirm":
            guard session.pairCode != nil else { return }
            session.remoteConfirmed = true
            if session.localConfirmed, let hello = session.peerHello {
                completeConnection(session, hello: hello, storePin: true)
            }
        case "pair_cancel":
            eventHandler?(.pairingEnded(session.id))
            drop(session, reason: "Pairing cancelled by phone")
        case "disconnect":
            drop(session, reason: "Disconnected from phone")
        case "mirror_stopped":
            if let deviceID = session.deviceID {
                eventHandler?(.mirrorStopped(deviceID: deviceID))
            }
        case "mirror_declined":
            if let deviceID = session.deviceID {
                eventHandler?(.mirrorDeclined(deviceID: deviceID))
            }
        case "mirror_state":
            // Repeated with every heartbeat so a lost stop frame cannot leave a
            // frozen mirror window behind.
            guard let deviceID = session.deviceID, control.value == "off" else { return }
            eventHandler?(.mirrorIdle(deviceID: deviceID))
        default:
            break
        }
    }

    private func finishPairing(_ session: PeerSession) {
        guard let hello = session.peerHello else { return }
        completeConnection(session, hello: hello, storePin: true)
    }

    private func completeConnection(_ session: PeerSession, hello: WireHello, storePin: Bool) {
        guard let fingerprint = session.peerFingerprint else { return }
        if storePin {
            let peer = TrustedPeer(
                fingerprint: fingerprint,
                deviceID: hello.deviceID,
                name: hello.name,
                model: hello.model,
                platform: hello.platform,
                pairedAt: Date()
            )
            trust.remember(peer)
        }
        session.connected = true
        session.pairCode = nil
        let connected = ConnectedPeer(
            sessionID: session.id,
            deviceID: hello.deviceID,
            name: hello.name,
            model: hello.model,
            osVersion: hello.osVersion ?? "Android",
            battery: hello.battery ?? 0,
            fingerprint: fingerprint,
            manufacturer: hello.manufacturer,
            screenWidth: hello.screenWidth,
            screenHeight: hello.screenHeight,
            densityDpi: hello.densityDpi
        )
        eventHandler?(.pairingEnded(session.id))
        eventHandler?(.connected(connected))
        sendControl("pair_ok", deviceID: identity.deviceID, to: session)
    }

    private func sendControl(_ action: String, deviceID: String? = nil, to session: PeerSession) {
        sendControl(action, value: deviceID, to: session)
    }

    private func sendControl(_ action: String, value: String?, to session: PeerSession) {
        let control = WireControl(kind: "control", action: action, value: value)
        if let data = try? WireCodec.frame(type: .control, message: control) {
            send(data, to: session)
        }
    }

    private func send(_ data: Data, to session: PeerSession) {
        session.connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func drop(sessionID: UUID, reason: String) {
        guard let session = sessions.removeValue(forKey: sessionID) else { return }
        logDrop(reason)
        session.connection.cancel()
        if let deviceID = session.deviceID, session.connected {
            eventHandler?(.disconnected(deviceID: deviceID, reason: reason))
        }
        if session.pairCode != nil {
            eventHandler?(.pairingEnded(session.id))
        }
    }

    private func drop(_ session: PeerSession, reason: String) {
        drop(sessionID: session.id, reason: reason)
    }

    private func logDrop(_ reason: String) {
        Self.logger.error("Dropping session: \(reason, privacy: .public)")
    }

    private func macModelName() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var value = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &value, &size, nil, 0)
        let bytes = value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

@MainActor
private final class PeerSession {
    let id = UUID()
    let connection: NWConnection
    var decoder = WireFrameDecoder()
    var peerFingerprint: String?
    var peerHello: WireHello?
    var deviceID: String?
    var pairCode: String?
    var localConfirmed = false
    var remoteConfirmed = false
    var connected = false
    var closing = false

    init(connection: NWConnection) {
        self.connection = connection
    }
}
