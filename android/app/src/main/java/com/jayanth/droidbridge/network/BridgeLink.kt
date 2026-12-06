package com.jayanth.droidbridge.network

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedTrustManager

sealed interface LinkEvent {
    data object Searching : LinkEvent
    data class Pairing(val code: String, val mac: MacHello) : LinkEvent
    data object PairingPending : LinkEvent
    data class Connected(val mac: MacHello) : LinkEvent
    data class Disconnected(val reason: String, val willReconnect: Boolean) : LinkEvent
    data class Failed(val message: String) : LinkEvent
    data class ClipboardReceived(val text: String) : LinkEvent
    data class ClipboardSent(val text: String) : LinkEvent
    data class FileReceived(val name: String) : LinkEvent
}

class BridgeLink(
    context: Context,
    private val onEvent: (LinkEvent) -> Unit,
) {
    companion object {
        @Volatile
        var active: BridgeLink? = null
            private set

        /** Set by MainActivity so the clipboard fallback only runs when visible. */
        @Volatile
        var appInForeground = false
    }

    private val appContext = context.applicationContext
    private val trust = TrustStore(appContext)
    private val fileReceiver = FileReceiver(appContext)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val main = Handler(Looper.getMainLooper())

    private var identity: AndroidIdentity? = null
    private var sslContext: SSLContext? = null
    private var discovery: MacDiscovery? = null
    @Volatile private var socket: SSLSocket? = null
    @Volatile private var input: DataInputStream? = null
    @Volatile private var output: DataOutputStream? = null
    private var connectionJob: Job? = null
    private var heartbeatJob: Job? = null
    private var reconnectJob: Job? = null

    private var started = false
    private var connecting = false
    private var manualDisconnect = false
    private var autoPair = false
    private var pairingSent = false
    private var currentMac: MacHello? = null
    private var localFingerprint: String? = null
    private var generation = 0
    private var lastClipboardFingerprint: String? = null

    init {
        active = this
    }

    fun start(allowNewPairing: Boolean = false, autoPair: Boolean = false) {
        if (started) {
            if (allowNewPairing) beginDiscovery()
            return
        }
        if (!allowNewPairing && trust.load() == null) return
        started = true
        manualDisconnect = false
        this.autoPair = autoPair
        emit(LinkEvent.Searching)
        scope.launch {
            try {
                ensureIdentity()
                beginDiscovery()
            } catch (error: Exception) {
                android.util.Log.e("DroidBridge", "Could not start secure session", error)
                emit(LinkEvent.Failed(error.message ?: "Could not start a secure session."))
            }
        }
    }

    fun pair() {
        if (pairingSent) return
        pairingSent = true
        scope.launch {
            send(WireProtocol.control("pair_confirm", identity?.fingerprint))
            emit(LinkEvent.PairingPending)
        }
    }

    fun reconnect() {
        if (started) return
        manualDisconnect = false
        start(allowNewPairing = trust.load() != null, autoPair = autoPair)
    }

    /**
     * Drops whatever socket we hold and starts looking again right away, so a
     * Mac that thinks the link is dead does not have to wait for a heartbeat
     * timeout before the phone shows up.
     */
    private fun forceReconnect() {
        manualDisconnect = false
        if (!started) {
            start(allowNewPairing = trust.load() != null, autoPair = autoPair)
            return
        }
        generation++
        closeSocket()
        connecting = false
        main.post { emit(LinkEvent.Searching) }
        scope.launch { beginDiscovery() }
    }

    fun disconnect() {
        manualDisconnect = true
        started = false
        closeSocket()
        discovery?.stop()
        discovery = null
        emit(LinkEvent.Disconnected("Disconnected from Mac", willReconnect = false))
    }

    fun stop() {
        started = false
        manualDisconnect = true
        closeSocket()
        discovery?.stop()
        discovery = null
        reconnectJob?.cancel()
        scope.cancel()
        if (active === this) active = null
    }

    fun currentClipboardText(): String? = runCatching {
        val manager = appContext.getSystemService(ClipboardManager::class.java) ?: return null
        val clip = manager.primaryClip ?: return null
        if (clip.itemCount == 0) return null
        clip.getItemAt(0).coerceToText(appContext)?.toString()?.takeIf { it.isNotBlank() }
    }.getOrNull()

    fun sendClipboard(text: String) {
        if (!started || output == null || text.isBlank()) {
            emit(LinkEvent.Failed("Not connected to your Mac."))
            return
        }
        lastClipboardFingerprint = fingerprint(text)
        android.util.Log.i("DroidBridge", "Clipboard sent (${text.length} chars)")
        val frame = WireProtocol.clipboard(text, localFingerprint ?: "android")
        // UI callbacks run on the main thread; a blocking socket write there
        // throws NetworkOnMainThreadException and would tear down the session.
        scope.launch { send(frame) }
        emit(LinkEvent.ClipboardSent(text))
    }

    /**
     * Android 10+ blocks background clipboard reads, so the fallback is to push
     * the clipboard when the app comes to the foreground.
     */
    fun syncClipboardOnForeground() {
        if (!started || socket == null) {
            android.util.Log.d("DroidBridge", "Clipboard push skipped: no secure session")
            return
        }
        val text = currentClipboardText()
        if (text == null) {
            android.util.Log.d("DroidBridge", "Clipboard push skipped: clipboard empty or unreadable")
            return
        }
        val fingerprint = fingerprint(text)
        if (fingerprint == lastClipboardFingerprint) {
            android.util.Log.d("DroidBridge", "Clipboard push skipped: already in sync")
            return
        }
        lastClipboardFingerprint = fingerprint
        val frame = WireProtocol.clipboard(text, localFingerprint ?: "android")
        scope.launch { send(frame) }
        emit(LinkEvent.ClipboardSent(text))
    }

    private fun applyClipboard(text: String) {
        android.util.Log.i("DroidBridge", "Clipboard received (${text.length} chars)")
        lastClipboardFingerprint = fingerprint(text)
        main.post {
            runCatching {
                val manager = appContext.getSystemService(ClipboardManager::class.java)
                manager?.setPrimaryClip(ClipData.newPlainText("DroidBridge", text))
            }
            onEvent(LinkEvent.ClipboardReceived(text))
        }
    }

    private fun fingerprint(text: String): String = "${text.length}:${text.hashCode()}"

    fun sendMirrorStopped() = sendControlNow("mirror_stopped", 700)

    /** The capture prompt was dismissed, so the Mac can drop its waiting window. */
    fun sendMirrorDeclined() = sendControlNow("mirror_declined", 500)

    /**
     * Control frames are usually fire-and-forget, but these two are sent while
     * the UI or service is going away, so a write from the main thread waits for
     * the frame to leave the socket instead of racing process teardown.
     */
    private fun sendControlNow(action: String, waitMillis: Long) {
        if (!started) return
        val frame = WireProtocol.control(action)
        if (Looper.myLooper() == Looper.getMainLooper()) {
            runBlocking {
                withTimeoutOrNull(waitMillis) {
                    withContext(Dispatchers.IO) { runCatching { send(frame) } }
                }
            }
        } else {
            scope.launch { runCatching { send(frame) } }
        }
    }

    fun sendVideo(
        width: Int,
        height: Int,
        rotation: Int,
        keyframe: Boolean,
        presentationTimeUs: Long,
        accessUnit: ByteArray,
    ) {
        if (!started || output == null) return
        send(WireProtocol.video(width, height, rotation, keyframe, presentationTimeUs, accessUnit))
    }

    private fun ensureIdentity() {
        if (identity != null && sslContext != null) return
        val loaded = AndroidIdentityStore.loadOrCreate(appContext)
        identity = loaded
        localFingerprint = loaded.fingerprint
        sslContext = createSslContext(loaded)
    }

    private fun beginDiscovery() {
        if (!started || manualDisconnect) return
        if (socket != null || connecting) return
        discovery?.stop()
        main.post { emit(LinkEvent.Searching) }
        val scanner = MacDiscovery(
            context = appContext,
            onFound = { mac -> onDiscovered(mac) },
            onError = { message -> emit(LinkEvent.Failed(message)) },
        )
        discovery = scanner
        scanner.start()
    }

    private fun onDiscovered(mac: MacDiscovery.DiscoveredMac) {
        android.util.Log.d("DroidBridge", "Discovered Mac ${mac.serviceName} at ${mac.host}:${mac.port}")
        if (!started || manualDisconnect || connecting || socket != null) return
        discovery?.stop()
        discovery = null
        connecting = true
        val myGeneration = ++generation
        connectionJob = scope.launch {
            try {
                ensureIdentity()
                val context = sslContext ?: error("TLS context unavailable")
                val ssl = openSocket(context, mac)
                socket = ssl
                input = DataInputStream(BufferedInputStream(ssl.inputStream))
                output = DataOutputStream(BufferedOutputStream(ssl.outputStream))

                val first = WireProtocol.read(input!!)
                if (first.type != WireProtocol.TYPE_HELLO) {
                    error("The Mac sent an unexpected first message.")
                }
                val hello = WireProtocol.parseHello(first.payload)
                if (hello.fingerprint.isBlank()) error("The Mac did not present a TLS identity.")
                val peer = ssl.session.peerCertificates.firstOrNull() as? X509Certificate
                    ?: error("The Mac did not present a TLS certificate.")
                val peerFingerprint = WireProtocol.fingerprint(peer.encoded)
                if (peerFingerprint != hello.fingerprint) {
                    error("The Mac's certificate did not match its hello.")
                }

                currentMac = hello
                // Warming the HID SDP cache is best-effort: a Bluetooth
                // permission problem must not abort a healthy TLS session.
                hello.bluetoothAddress?.let { address ->
                    runCatching {
                        com.jayanth.droidbridge.BluetoothHidConnector.connect(appContext, address)
                    }.onFailure {
                        android.util.Log.w("DroidBridge", "HID cache warm-up failed: ${it.javaClass.simpleName}")
                    }
                }
                val trusted = trust.load()?.fingerprint == hello.fingerprint
                val ownFingerprint = localFingerprint ?: error("Local identity unavailable")
                val paired = trusted
                val metrics = appContext.resources.displayMetrics
                // The app window excludes the system bars; the Mac wants the real
                // panel size, which maximumWindowMetrics reports without any
                // privileged access.
                val bounds = appContext
                    .getSystemService(android.view.WindowManager::class.java)
                    ?.maximumWindowMetrics
                    ?.bounds
                val screenWidth = bounds?.width() ?: metrics.widthPixels
                val screenHeight = bounds?.height() ?: metrics.heightPixels
                val manufacturer = android.os.Build.MANUFACTURER
                    .replaceFirstChar { it.uppercase() }
                send(
                    WireProtocol.hello(
                        deviceId = AndroidIdentityStore.deviceId(appContext, ownFingerprint),
                        name = "$manufacturer ${android.os.Build.MODEL}",
                        model = android.os.Build.MODEL,
                        fingerprint = ownFingerprint,
                        paired = paired,
                        battery = batteryLevel(),
                        osVersion = "Android ${android.os.Build.VERSION.RELEASE}",
                        manufacturer = manufacturer,
                        screenWidth = screenWidth,
                        screenHeight = screenHeight,
                        densityDpi = metrics.densityDpi,
                        sdkInt = android.os.Build.VERSION.SDK_INT,
                    ),
                )

                android.util.Log.i(
                    "DroidBridge",
                    if (trusted) "Connected securely to ${hello.name}" else "Pairing with ${hello.name}",
                )

                if (!trusted || !hello.paired) {
                    val code = WireProtocol.pairingCode(ownFingerprint, hello.fingerprint)
                    emit(LinkEvent.Pairing(code, hello))
                    if (autoPair) pair()
                }

                // A cold start resumes before the socket exists, so also push the
                // phone clipboard once the session is ready and we are visible.
                if (appInForeground) syncClipboardOnForeground()

                startHeartbeat()
                while (scope.isActive && socket != null && myGeneration == generation) {
                    val frame = WireProtocol.read(input!!)
                    when (frame.type) {
                        WireProtocol.TYPE_CONTROL -> {
                            val control = WireProtocol.parseControl(frame.payload)
                            when (control.action) {
                                "pair_ok" -> {
                                    val mac = currentMac ?: continue
                                    trust.save(
                                        TrustedMac(
                                            fingerprint = mac.fingerprint,
                                            deviceId = mac.deviceId,
                                            name = mac.name,
                                            model = mac.model,
                                            osVersion = mac.osVersion,
                                            pairedAt = System.currentTimeMillis(),
                                        ),
                                    )
                                    pairingSent = false
                                    emit(LinkEvent.Connected(mac))
                                }

                                "pair_cancel" -> {
                                    manualDisconnect = true
                                    started = false
                                    emit(LinkEvent.Disconnected("Pairing cancelled by Mac", willReconnect = false))
                                    return@launch
                                }

                                "disconnect" -> {
                                    // The Mac keeps the pairing and stops
                                    // advertising, so stay willing to dial back
                                    // in the moment it reopens. That is what
                                    // Reconnect on the Mac relies on.
                                    manualDisconnect = false
                                    started = true
                                    closeSocket()
                                    emit(
                                        LinkEvent.Disconnected(
                                            "Disconnected from Mac",
                                            willReconnect = true,
                                        ),
                                    )
                                    return@launch
                                }

                                "start_mirror" -> {
                                    // Foreground: the consent sheet can open
                                    // directly. Background: a tap-to-open
                                    // notification is the only allowed route.
                                    val taken = appInForeground &&
                                        com.jayanth.droidbridge.mirror.MirrorLauncher.request()
                                    if (!taken) {
                                        com.jayanth.droidbridge.mirror.MirrorService
                                            .promptStart(appContext)
                                    }
                                }

                                "reconnect" -> {
                                    android.util.Log.i("DroidBridge", "Mac asked for a fresh session")
                                    forceReconnect()
                                    return@launch
                                }

                                "keyframe" -> com.jayanth.droidbridge.mirror.MirrorService.requestKeyFrame()
                                "stop_mirror" -> {
                                    android.util.Log.i("DroidBridge", "Mac requested stop_mirror")
                                    if (com.jayanth.droidbridge.mirror.MirrorService.isRunning) {
                                        com.jayanth.droidbridge.mirror.MirrorService.stop(appContext)
                                    }
                                }

                                "clipboard_request" -> currentClipboardText()?.let { sendClipboard(it) }

                                "keep_awake" -> com.jayanth.droidbridge.mirror.MirrorService.setKeepAwake(
                                    appContext,
                                    control.value != "off",
                                )

                                "screen_off" -> com.jayanth.droidbridge.mirror.MirrorService.setScreenOff(
                                    appContext,
                                    control.value != "off",
                                )
                            }
                        }

                        WireProtocol.TYPE_PING -> send(WireProtocol.ping(frame.payload))

                        WireProtocol.TYPE_CLIPBOARD -> {
                            val text = WireProtocol.parseClipboard(frame.payload)
                            if (text.isNotEmpty()) applyClipboard(text)
                        }

                        WireProtocol.TYPE_FILE -> {
                            val parsed = runCatching {
                                WireProtocol.parseFileChunk(frame.payload)
                            }.getOrNull()
                            if (parsed != null) {
                                val name = fileReceiver.append(parsed.first, parsed.second)
                                if (name != null) {
                                    android.util.Log.i("DroidBridge", "File saved to Downloads: $name")
                                    emit(LinkEvent.FileReceived(name))
                                }
                            }
                        }

                        else -> Unit
                    }
                }
            } catch (error: Exception) {
                android.util.Log.w("DroidBridge", "Secure session failed", error)
                if (myGeneration == generation && !manualDisconnect) {
                    emit(
                        LinkEvent.Disconnected(
                            reason = error.message ?: "The secure connection closed.",
                            willReconnect = started && trust.load() != null,
                        ),
                    )
                }
            } finally {
                if (myGeneration == generation) {
                    closeSocket()
                    connecting = false
                    pairingSent = false
                    if (started && !manualDisconnect) scheduleReconnect()
                }
            }
        }
    }

    private fun scheduleReconnect() {
        if (!started || manualDisconnect || trust.load() == null) return
        if (reconnectJob?.isActive == true) return
        reconnectJob = scope.launch {
            delay(1_500)
            if (started && !manualDisconnect && socket == null) {
                beginDiscovery()
            }
        }
    }

    private fun startHeartbeat() {
        heartbeatJob?.cancel()
        heartbeatJob = scope.launch {
            while (isActive) {
                delay(5_000)
                if (socket == null) break
                send(WireProtocol.ping())
                // Mirroring is owned by this phone, so keep telling the Mac
                // whether a capture is running. A single lost stop frame used
                // to leave the Mac showing a frozen last frame forever.
                val state = if (com.jayanth.droidbridge.mirror.MirrorService.isRunning) "on" else "off"
                send(WireProtocol.control("mirror_state", state))
            }
        }
    }

    private fun openSocket(context: SSLContext, mac: MacDiscovery.DiscoveredMac): SSLSocket {
        val raw = Socket()
        raw.tcpNoDelay = true
        raw.keepAlive = true
        raw.connect(InetSocketAddress(mac.host, mac.port), 6_000)
        val ssl = context.socketFactory.createSocket(raw, mac.host, mac.port, true) as SSLSocket
        ssl.useClientMode = true
        ssl.enabledProtocols = arrayOf("TLSv1.3")
        val parameters = ssl.sslParameters
        parameters.endpointIdentificationAlgorithm = null
        ssl.sslParameters = parameters
        ssl.soTimeout = 10_000
        ssl.startHandshake()
        // Block on reads after the handshake: a backgrounded app can be frozen by
        // OEM power management, and a read timeout then looks like a dead link and
        // tears down a healthy mirror session. Liveness comes from heartbeats and
        // TCP keepalive instead.
        ssl.soTimeout = 0
        return ssl
    }

    @Synchronized
    private fun send(data: ByteArray) {
        val stream = output ?: return
        try {
            WireProtocol.write(stream, data)
        } catch (error: Exception) {
            android.util.Log.w("DroidBridge", "Send failed: ${error.javaClass.simpleName}: ${error.message}")
            closeSocket()
        }
    }

    private fun closeSocket() {
        heartbeatJob?.cancel()
        heartbeatJob = null
        runCatching { socket?.close() }
        socket = null
        input = null
        output = null
    }

    private fun createSslContext(identity: AndroidIdentity): SSLContext {
        val trustAll = object : X509ExtendedTrustManager() {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = Unit
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: javax.net.ssl.SSLEngine?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: javax.net.ssl.SSLEngine?) = Unit
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val context = SSLContext.getInstance("TLS")
        context.init(identity.keyManagers, arrayOf(trustAll), SecureRandom())
        return context
    }

    private fun batteryLevel(): Int {
        val manager = appContext.getSystemService(android.content.Context.BATTERY_SERVICE)
            as? android.os.BatteryManager
        return manager?.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY) ?: -1
    }

    private fun emit(event: LinkEvent) {
        main.post { onEvent(event) }
    }
}
