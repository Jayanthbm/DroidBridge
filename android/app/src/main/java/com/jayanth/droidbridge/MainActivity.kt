package com.jayanth.droidbridge

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.Settings
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import com.jayanth.droidbridge.mirror.MirrorService
import com.jayanth.droidbridge.network.BridgeLink
import com.jayanth.droidbridge.ui.DroidBridgeApp
import com.jayanth.droidbridge.ui.theme.DroidBridgeTheme

class MainActivity : ComponentActivity() {
    private val projectionManager by lazy {
        getSystemService(MediaProjectionManager::class.java)
    }

    private val projectionLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val data = result.data
        if (result.resultCode == RESULT_OK && data != null) {
            MirrorService.start(this, result.resultCode, data)
            window.decorView.post { updateKeepScreenOn() }
        }
    }

    private val notificationLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) {
        launchProjectionConsent()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val initialScreen = intent.getStringExtra("screen")
        val autoPair = intent.getBooleanExtra("autoPair", false)
        setContent {
            DroidBridgeTheme {
                DroidBridgeApp(
                    initialScreen = initialScreen,
                    autoPair = autoPair,
                    onToggleMirroring = ::toggleMirroring,
                    onOpenBluetoothSettings = ::openBluetoothSettings,
                )
            }
        }
        if (intent.getBooleanExtra("autoMirror", false)) {
            window.decorView.post { toggleMirroring() }
        }
    }

    override fun onResume() {
        super.onResume()
        // Android blocks background clipboard reads, so bringing the app forward
        // is the supported fallback for pushing phone text to the Mac.
        BridgeLink.appInForeground = true
        BridgeLink.active?.syncClipboardOnForeground()
        updateKeepScreenOn()
    }

    override fun onPause() {
        BridgeLink.appInForeground = false
        super.onPause()
    }

    private fun updateKeepScreenOn() {
        if (MirrorService.isRunning && MirrorService.keepAwake) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    private fun openBluetoothSettings() {
        runCatching {
            startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
        }
    }

    private fun toggleMirroring() {
        if (MirrorService.isRunning) {
            MirrorService.stop(this)
            window.decorView.post { updateKeepScreenOn() }
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            launchProjectionConsent()
        }
    }

    private fun launchProjectionConsent() {
        projectionLauncher.launch(projectionManager.createScreenCaptureIntent())
    }
}
