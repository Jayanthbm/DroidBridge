package com.jayanth.droidbridge.mirror

import android.os.Handler
import android.os.Looper

/**
 * Android only grants screen capture to a visible activity, so a request that
 * arrives while DroidBridge is in the foreground can go straight to the system
 * consent dialog. When no activity is showing, [request] reports false and the
 * caller falls back to a notification the user can tap.
 */
object MirrorLauncher {
    @Volatile
    private var handler: (() -> Unit)? = null

    fun attach(action: () -> Unit) {
        handler = action
    }

    fun detach() {
        handler = null
    }

    /** Returns true when a visible activity took the request. */
    fun request(): Boolean {
        val action = handler ?: return false
        Handler(Looper.getMainLooper()).post { action() }
        return true
    }
}
