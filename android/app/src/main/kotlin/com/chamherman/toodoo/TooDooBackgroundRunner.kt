package com.chamherman.toodoo

import android.content.BroadcastReceiver
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/** Shared ANR-safe background executor helper wrapping `BroadcastReceiver.goAsync()`. */
object TooDooBackgroundRunner {
    private val defaultExecutor: Executor = Executors.newSingleThreadExecutor()

    @Volatile
    var executorOverride: Executor? = null

    fun runAsync(receiver: BroadcastReceiver, block: () -> Unit) {
        val pendingResult: BroadcastReceiver.PendingResult? = receiver.goAsync()
        val executor = executorOverride ?: defaultExecutor
        executor.execute {
            try {
                block()
            } finally {
                pendingResult?.finish()
            }
        }
    }

    fun runWork(block: () -> Unit) {
        val executor = executorOverride ?: defaultExecutor
        executor.execute(block)
    }
}
