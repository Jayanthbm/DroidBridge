package com.jayanth.droidbridge

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log

/**
 * Populates the phone's SDP cache for the Mac's HID device record.
 *
 * The Mac opens the HID control and interrupt channels itself; Android's HID
 * host accepts them from a bonded HID device. This helper only makes Android
 * perform service discovery for the bonded Mac, so the phone has the HID record
 * cached before that connection arrives. It never calls privileged profile APIs.
 */
object BluetoothHidConnector {
    private const val TAG = "DroidBridgeHid"
    private const val ACTION_UUID = BluetoothDevice.ACTION_UUID
    private var lastAttemptAt = 0L
    private var pendingReceiver: BroadcastReceiver? = null

    fun connect(context: Context, macAddress: String) {
        val address = macAddress.trim()
        if (address.isEmpty()) return
        val appContext = context.applicationContext
        val manager = appContext.getSystemService(BluetoothManager::class.java) ?: return
        val adapter = manager.adapter ?: return
        if (!adapter.isEnabled) return

        val now = SystemClock.elapsedRealtime()
        synchronized(this) {
            if (now - lastAttemptAt < 2_000) return
            lastAttemptAt = now
        }

        val device = try {
            adapter.getRemoteDevice(address)
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "Invalid Mac Bluetooth address: $address")
            return
        }
        // On Android 12+ reading the bond state needs BLUETOOTH_CONNECT. A
        // missing grant must never take down the Wi-Fi session that is pairing
        // at the same moment, so skip the HID cache warm-up instead.
        val bondState = try {
            device.bondState
        } catch (error: SecurityException) {
            Log.i(TAG, "Bluetooth permission missing; skipping HID cache warm-up")
            return
        }
        if (bondState != BluetoothDevice.BOND_BONDED) {
            Log.i(TAG, "Mac $address is not bonded yet")
            return
        }

        fetchServices(appContext, device)
    }

    @SuppressLint("MissingPermission")
    private fun fetchServices(appContext: Context, device: BluetoothDevice) {
        synchronized(this) {
            pendingReceiver?.let { runCatching { appContext.unregisterReceiver(it) } }
            pendingReceiver = null
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != ACTION_UUID) return
                val extra = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE) as? BluetoothDevice
                if (extra?.address?.equals(device.address, ignoreCase = true) != true) return
                val uuids = intent.getParcelableArrayExtra(BluetoothDevice.EXTRA_UUID)
                    ?.mapNotNull { it as? android.os.ParcelUuid }
                    ?: emptyList()
                Log.i(TAG, "SDP result for ${device.address}: ${uuids.joinToString { it.uuid.toString() }}")
                if (uuids.any { it.uuid.toString().startsWith("00001124", ignoreCase = true) }) {
                    Log.i(TAG, "Mac exposes the HID service UUID")
                }
                release(appContext, this)
            }
        }
        synchronized(this) { pendingReceiver = receiver }
        try {
            appContext.registerReceiver(receiver, IntentFilter(ACTION_UUID))
            val started = device.fetchUuidsWithSdp()
            Log.i(TAG, "SDP fetch requested for ${device.address}: started=$started cached=${device.uuids?.joinToString { it.uuid.toString() } ?: "none"}")
        } catch (error: Throwable) {
            Log.w(TAG, "SDP fetch failed: ${error.javaClass.simpleName}: ${error.message}")
            release(appContext, receiver)
            return
        }
        Handler(Looper.getMainLooper()).postDelayed({
            release(appContext, receiver)
            Log.i(TAG, "SDP cache for ${device.address}: ${device.uuids?.joinToString { it.uuid.toString() } ?: "none"}")
        }, 12_000)
    }

    private fun release(context: Context, receiver: BroadcastReceiver) {
        synchronized(this) {
            if (pendingReceiver !== receiver) return
            pendingReceiver = null
        }
        runCatching { context.unregisterReceiver(receiver) }
    }
}
