package com.chamherman.toodoo

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/** Shared ANR-safe background executor helper wrapping `BroadcastReceiver.goAsync()`. */
object TooDooBackgroundRunner {
    private val defaultExecutor: Executor = Executors.newSingleThreadExecutor()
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
}

/** Anti-loop swipe-burst backoff tracker for Sticky `deleteIntent` dismissals. */
object TooDooStickyGuard {
    private const val PREFS_NAME = "toodoo_sticky_guard_prefs"
    private const val BURST_WINDOW_MS = 5_000L
    private const val MAX_IMMEDIATE_IN_WINDOW = 2
    private val BACKOFF_STEPS_MS = longArrayOf(5_000L, 15_000L, 60_000L)

    var nowMillisOverride: (() -> Long)? = null

    private fun nowMillis(): Long = nowMillisOverride?.invoke() ?: System.currentTimeMillis()

    data class RepostDecision(
        val allowImmediate: Boolean,
        val retryDelayMs: Long,
    )

    fun evaluateRepost(context: Context, reminderId: String): RepostDecision {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = nowMillis()
        val windowStart = prefs.getLong("${reminderId}_windowStart", 0L)
        val cooldownUntil = prefs.getLong("${reminderId}_cooldownUntil", 0L)
        var burstCount = prefs.getInt("${reminderId}_burstCount", 0)
        var backoffLevel = prefs.getInt("${reminderId}_backoffLevel", 0)

        if (cooldownUntil > now) {
            return RepostDecision(allowImmediate = false, retryDelayMs = cooldownUntil - now)
        }

        val insideBurst = windowStart > 0L && (now - windowStart) <= BURST_WINDOW_MS
        if (!insideBurst) {
            prefs.edit()
                .putLong("${reminderId}_windowStart", now)
                .putInt("${reminderId}_burstCount", 1)
                .putLong("${reminderId}_cooldownUntil", 0L)
                .putInt("${reminderId}_backoffLevel", 0)
                .apply()
            return RepostDecision(allowImmediate = true, retryDelayMs = 0L)
        }

        burstCount += 1
        if (burstCount <= MAX_IMMEDIATE_IN_WINDOW) {
            prefs.edit().putInt("${reminderId}_burstCount", burstCount).apply()
            return RepostDecision(allowImmediate = true, retryDelayMs = 0L)
        }

        val delay = BACKOFF_STEPS_MS[backoffLevel.coerceAtMost(BACKOFF_STEPS_MS.lastIndex)]
        backoffLevel += 1
        prefs.edit()
            .putInt("${reminderId}_burstCount", burstCount)
            .putInt("${reminderId}_backoffLevel", backoffLevel)
            .putLong("${reminderId}_cooldownUntil", now + delay)
            .apply()
        return RepostDecision(allowImmediate = false, retryDelayMs = delay)
    }

    fun clear(context: Context, reminderId: String) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit()
            .remove("${reminderId}_windowStart")
            .remove("${reminderId}_burstCount")
            .remove("${reminderId}_cooldownUntil")
            .remove("${reminderId}_backoffLevel")
            .apply()
    }

    fun resetAllForTesting(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().clear().apply()
    }
}

/** Handles swipe / "Clear All" dismissals and deferred anti-loop Sticky recovery silently via SQLite. */
class StickyDismissedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: return
        val isDelayedRecover = intent.action == ACTION_STICKY_RECOVER

        TooDooBackgroundRunner.runAsync(this) {
            TooDooNativeStore.openIfExists(context)?.use { store ->
                val reminder = store.loadReminder(reminderId) ?: return@use
                if (reminder.state != "due" || !reminder.sticky) {
                    TooDooStickyGuard.clear(context, reminderId)
                    return@use
                }

                if (!isDelayedRecover) {
                    val decision = TooDooStickyGuard.evaluateRepost(context, reminderId)
                    if (!decision.allowImmediate) {
                        TooDooAlarmScheduler.scheduleStickyRecover(
                            context = context,
                            reminderId = reminderId,
                            triggerAtMillis = TooDooClockProvider.nowMillis() + decision.retryDelayMs,
                        )
                        return@use
                    }
                }

                val prefs = store.loadPreferences()
                val silentPayload = TooDooNativeReconciler.buildNotificationPayload(
                    reminder = reminder,
                    prefs = prefs,
                    silent = true,
                )
                TooDooNotificationHelper.postNotification(context, silentPayload)
            }
        }
    }

    companion object {
        const val ACTION_STICKY_DISMISSED = "com.chamherman.toodoo.action.STICKY_DISMISSED"
        const val ACTION_STICKY_RECOVER = "com.chamherman.toodoo.action.STICKY_RECOVER"
    }
}
