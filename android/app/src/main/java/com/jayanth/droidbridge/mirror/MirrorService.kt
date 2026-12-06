package com.jayanth.droidbridge.mirror

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import com.jayanth.droidbridge.MainActivity
import com.jayanth.droidbridge.R
import com.jayanth.droidbridge.network.BridgeLink

class MirrorService : Service() {
    companion object {
        private const val ACTION_START = "com.jayanth.droidbridge.mirror.START"
        private const val ACTION_STOP = "com.jayanth.droidbridge.mirror.STOP"
        private const val EXTRA_RESULT_CODE = "resultCode"
        private const val EXTRA_RESULT_DATA = "resultData"
        private const val CHANNEL_ID = "droidbridge.mirroring"
        private const val NOTIFICATION_ID = 4201
        private const val REQUEST_CHANNEL_ID = "droidbridge.requests"
        private const val REQUEST_NOTIFICATION_ID = 4202

        @Volatile
        var isRunning = false
            private set

        @Volatile
        var onRunningChanged: ((Boolean) -> Unit)? = null

        @Volatile
        var keepAwake = true

        fun setKeepAwake(context: Context, enabled: Boolean) {
            keepAwake = enabled
            instance?.applyKeepAwake(enabled)
        }

        /**
         * Blank the phone's own panel while it mirrors. Android has no public
         * API to power the display off, so the panel is driven to its lowest
         * brightness and the real value is restored when mirroring stops.
         */
        @Volatile
        var screenOff = false

        fun setScreenOff(context: Context, enabled: Boolean) {
            screenOff = enabled
            instance?.applyScreenOff()
        }

        @Volatile
        private var instance: MirrorService? = null

        fun start(context: Context, resultCode: Int, data: Intent) {
            val intent = Intent(context, MirrorService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_RESULT_CODE, resultCode)
                putExtra(EXTRA_RESULT_DATA, data)
            }
            context.startForegroundService(intent)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, MirrorService::class.java))
        }

        fun requestKeyFrame() {
            instance?.encoder?.requestKeyFrame()
        }

        /**
         * The Mac cannot start capture itself: Android only hands out a
         * MediaProjection token to a foreground activity after the person
         * holding the phone approves it. So the Mac's request becomes a
         * notification the user can tap, which opens the consent dialog.
         */
        fun promptStart(context: Context) {
            if (isRunning) {
                android.util.Log.i("DroidBridge", "Mirror request ignored, already running")
                return
            }
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            val channel = NotificationChannel(
                REQUEST_CHANNEL_ID,
                "Requests from your Mac",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Prompts your Mac sends to this phone."
            }
            manager.createNotificationChannel(channel)

            val open = Intent(context, MainActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                putExtra("autoMirror", true)
            }
            val pending = PendingIntent.getActivity(
                context,
                2,
                open,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = Notification.Builder(context, REQUEST_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle("Start mirroring?")
                .setContentText("Your Mac is ready. Tap to share this screen.")
                .setContentIntent(pending)
                .setAutoCancel(true)
                .setPriority(Notification.PRIORITY_HIGH)
                .build()
            manager.notify(REQUEST_NOTIFICATION_ID, notification)
        }

        fun dismissStartPrompt(context: Context) {
            context.getSystemService(NotificationManager::class.java)
                ?.cancel(REQUEST_NOTIFICATION_ID)
        }

        private fun setRunning(value: Boolean) {
            isRunning = value
            Handler(Looper.getMainLooper()).post { onRunningChanged?.invoke(value) }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var projection: MediaProjection? = null
    private var encoder: ScreenEncoder? = null
    private var projectionCallback: MediaProjection.Callback? = null
    private var stopping = false
    private var wakeLock: PowerManager.WakeLock? = null
    private var savedBrightness: Int? = null
    private var savedBrightnessMode: Int? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopMirroring()
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_START -> {
                stopping = false
                startForegroundNotification()
                val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0)
                val data = resultData(intent)
                if (data == null || resultCode == 0) {
                    stopMirroring()
                    stopSelf()
                    return START_NOT_STICKY
                }
                startProjection(resultCode, data)
                return START_NOT_STICKY
            }

            else -> return START_NOT_STICKY
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        stopMirroring()
        instance = null
        super.onDestroy()
    }

    private fun startProjection(resultCode: Int, data: Intent) {
        if (projection != null) return
        try {
            val manager = getSystemService(MediaProjectionManager::class.java)
            val created = manager.getMediaProjection(resultCode, data)
                ?: error("The screen capture permission was not granted.")
            projection = created
            val callback = object : MediaProjection.Callback() {
                override fun onStop() {
                    mainHandler.post {
                        if (!stopping) {
                            stopMirroring("system media projection stopped")
                            stopSelf()
                        }
                    }
                }
            }
            projectionCallback = callback
            created.registerCallback(callback, mainHandler)

            val screenEncoder = ScreenEncoder(
                context = this,
                projection = created,
                onFrame = { frame ->
                    BridgeLink.active?.sendVideo(
                        width = frame.width,
                        height = frame.height,
                        rotation = frame.rotation,
                        keyframe = frame.keyframe,
                        presentationTimeUs = frame.presentationTimeUs,
                        accessUnit = frame.data,
                    )
                },
                onError = { message ->
                    android.util.Log.w("DroidBridge", "Screen encoder: $message")
                    mainHandler.post {
                        if (!stopping) {
                            stopMirroring("encoder error: $message")
                            stopSelf()
                        }
                    }
                },
            )
            encoder = screenEncoder
            dismissStartPrompt(this)
            setRunning(true)
            acquireWakeLock()
            screenEncoder.start()
            applyScreenOff()
        } catch (error: Exception) {
            android.util.Log.w("DroidBridge", "Could not start mirroring", error)
            stopMirroring("capture could not start")
            stopSelf()
        }
    }

    private fun stopMirroring(reason: String = "stop requested") {
        if (stopping) return
        stopping = true
        android.util.Log.i("DroidBridge", "Mirroring stopped: $reason")
        BridgeLink.active?.sendMirrorStopped()
        encoder?.stop()
        encoder = null
        projectionCallback?.let { callback ->
            runCatching { projection?.unregisterCallback(callback) }
        }
        projectionCallback = null
        runCatching { projection?.stop() }
        projection = null
        releaseWakeLock()
        restoreBrightness()
        setRunning(false)
        stopForeground(STOP_FOREGROUND_REMOVE)
    }

    private fun applyKeepAwake(enabled: Boolean) {
        if (enabled && encoder != null) acquireWakeLock() else releaseWakeLock()
    }

    private fun applyScreenOff() {
        if (screenOff && encoder != null) blankPanel() else restoreBrightness()
    }

    private fun blankPanel() {
        if (savedBrightness != null) return
        if (!Settings.System.canWrite(this)) {
            android.util.Log.w(
                "DroidBridge",
                "Screen-off mirroring needs the Modify system settings permission",
            )
            promptScreenOffPermission()
            return
        }
        runCatching {
            val resolver = contentResolver
            savedBrightness = Settings.System.getInt(
                resolver,
                Settings.System.SCREEN_BRIGHTNESS,
                128,
            )
            savedBrightnessMode = Settings.System.getInt(
                resolver,
                Settings.System.SCREEN_BRIGHTNESS_MODE,
                Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
            )
            Settings.System.putInt(
                resolver,
                Settings.System.SCREEN_BRIGHTNESS_MODE,
                Settings.System.SCREEN_BRIGHTNESS_MODE_MANUAL,
            )
            Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, 0)
            android.util.Log.i("DroidBridge", "Phone panel blanked for mirroring")
        }.onFailure {
            android.util.Log.w("DroidBridge", "Could not blank the phone screen", it)
            savedBrightness = null
            savedBrightnessMode = null
        }
    }

    /** Puts the panel back exactly as it was, whenever mirroring ends. */
    private fun restoreBrightness() {
        val brightness = savedBrightness ?: return
        val mode = savedBrightnessMode
        savedBrightness = null
        savedBrightnessMode = null
        runCatching {
            val resolver = contentResolver
            Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS, brightness)
            if (mode != null) {
                Settings.System.putInt(resolver, Settings.System.SCREEN_BRIGHTNESS_MODE, mode)
            }
            android.util.Log.i("DroidBridge", "Phone brightness restored to $brightness")
        }.onFailure {
            android.util.Log.w("DroidBridge", "Could not restore phone brightness", it)
        }
    }

    /** WRITE_SETTINGS is a special access grant, so it is requested by notification. */
    private fun promptScreenOffPermission() {
        val manager = getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(
            NotificationChannel(
                REQUEST_CHANNEL_ID,
                "Requests from your Mac",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply { description = "Prompts your Mac sends to this phone." },
        )
        val open = PendingIntent.getActivity(
            this,
            3,
            Intent(
                Settings.ACTION_MANAGE_WRITE_SETTINGS,
                Uri.parse("package:$packageName"),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = Notification.Builder(this, REQUEST_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle("Allow screen-off mirroring")
            .setContentText("Let DroidBridge blank this panel while it mirrors to your Mac.")
            .setContentIntent(open)
            .setAutoCancel(true)
            .setPriority(Notification.PRIORITY_HIGH)
            .build()
        manager.notify(REQUEST_NOTIFICATION_ID + 1, notification)
    }

    @Suppress("DEPRECATION")
    private fun acquireWakeLock() {
        if (!keepAwake || encoder == null || wakeLock?.isHeld == true) return
        runCatching {
            val power = getSystemService(PowerManager::class.java)
            val lock = power.newWakeLock(
                PowerManager.SCREEN_BRIGHT_WAKE_LOCK or
                    PowerManager.ACQUIRE_CAUSES_WAKEUP or
                    PowerManager.ON_AFTER_RELEASE,
                "DroidBridge:mirroring",
            )
            lock.setReferenceCounted(false)
            lock.acquire()
            wakeLock = lock
            android.util.Log.i("DroidBridge", "Screen wake lock held for mirroring")
        }.onFailure {
            android.util.Log.w("DroidBridge", "Could not keep the screen awake", it)
        }
    }

    private fun releaseWakeLock() {
        runCatching { wakeLock?.release() }
        wakeLock = null
    }

    private fun startForegroundNotification() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, MirrorService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_launcher_foreground)
            .setContentTitle("Mirroring your screen")
            .setContentText("DroidBridge is streaming this display over Wi-Fi.")
            .setContentIntent(openIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "Stop",
                    stopIntent,
                ).build(),
            )
            .build()
    }

    private fun createChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Screen mirroring",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Shown while DroidBridge is mirroring your screen."
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    @Suppress("DEPRECATION")
    private fun resultData(intent: Intent): Intent? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            intent.getParcelableExtra(EXTRA_RESULT_DATA)
        }
}
