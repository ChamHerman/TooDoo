package com.chamherman.toodoo

import android.os.Handler
import android.os.Looper

/** Lightweight main-thread observer notifying Flutter when native receivers mutate SQLite or permissions. */
object TooDooNativeSyncBus {
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var databaseListener: (() -> Unit)? = null

    @Volatile
    private var healthCheckListener: (() -> Unit)? = null

    fun setListener(callback: (() -> Unit)?) {
        setDatabaseListener(callback)
    }

    fun setDatabaseListener(callback: (() -> Unit)?) {
        databaseListener = callback
    }

    fun setHealthCheckListener(callback: (() -> Unit)?) {
        healthCheckListener = callback
    }

    fun notifyDatabaseChanged() {
        dispatchOnMain { databaseListener?.invoke() }
    }

    fun notifyHealthCheckChanged() {
        dispatchOnMain { healthCheckListener?.invoke() }
    }

    private fun dispatchOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }
}
