package com.chamherman.toodoo

import android.os.Handler
import android.os.Looper

/** Lightweight main-thread observer notifying Flutter when native receivers mutate SQLite. */
object TooDooNativeSyncBus {
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var listener: (() -> Unit)? = null

    fun setListener(callback: (() -> Unit)?) {
        listener = callback
    }

    fun notifyDatabaseChanged() {
        val current = listener ?: return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            current.invoke()
        } else {
            mainHandler.post { listener?.invoke() }
        }
    }
}
