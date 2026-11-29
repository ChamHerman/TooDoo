package com.chamherman.toodoo

import android.content.Context

/**
 * Thread-safe, durable per-reminder swipe-burst backoff tracker and cancellation
 * generation token preventing OS `deleteIntent` loops and TOCTOU ghost notifications.
 */
object TooDooStickyGuard {
    private const val PREFS_NAME = "toodoo_sticky_guard_prefs"
    private const val BURST_WINDOW_MS = 5_000L
    private const val CALM_RESET_MS = 120_000L
    private const val MAX_IMMEDIATE_IN_WINDOW = 2
    private val BACKOFF_STEPS_MS = longArrayOf(5_000L, 15_000L, 60_000L)

    data class RepostDecision(
        val allowImmediate: Boolean,
        val retryDelayMs: Long,
    )

    @Synchronized
    fun evaluateSwipeRepost(context: Context, reminderId: String): RepostDecision {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val now = TooDooClockProvider.nowMillis()
        val windowStart = prefs.getLong("${reminderId}_windowStart", 0L)
        val lastDismiss = prefs.getLong("${reminderId}_lastDismiss", 0L)
        val cooldownUntil = prefs.getLong("${reminderId}_cooldownUntil", 0L)
        var burstCount = prefs.getInt("${reminderId}_burstCount", 0)
        var backoffLevel = prefs.getInt("${reminderId}_backoffLevel", 0)

        // Clamp against backwards clock jumps > max backoff step.
        val maxBackoff = BACKOFF_STEPS_MS.last()
        if (cooldownUntil > now && (cooldownUntil - now) <= maxBackoff) {
            return RepostDecision(allowImmediate = false, retryDelayMs = cooldownUntil - now)
        }

        // Long calm gap without OS dismissals resets loop escalation cleanly.
        if (lastDismiss == 0L || now < lastDismiss || (now - lastDismiss) >= CALM_RESET_MS) {
            prefs.edit()
                .putLong("${reminderId}_windowStart", now)
                .putLong("${reminderId}_lastDismiss", now)
                .putInt("${reminderId}_burstCount", 1)
                .putLong("${reminderId}_cooldownUntil", 0L)
                .putInt("${reminderId}_backoffLevel", 0)
                .commit()
            return RepostDecision(allowImmediate = true, retryDelayMs = 0L)
        }

        // If already in an active backoff cycle, any subsequent swipe before calm resets escalates cleanly.
        if (backoffLevel > 0) {
            val stepDelay = BACKOFF_STEPS_MS[backoffLevel.coerceAtMost(BACKOFF_STEPS_MS.lastIndex)]
            val nextLevel = (backoffLevel + 1).coerceAtMost(BACKOFF_STEPS_MS.lastIndex)
            prefs.edit()
                .putLong("${reminderId}_lastDismiss", now)
                .putInt("${reminderId}_burstCount", burstCount + 1)
                .putInt("${reminderId}_backoffLevel", nextLevel)
                .putLong("${reminderId}_cooldownUntil", now + stepDelay)
                .commit()
            return RepostDecision(allowImmediate = false, retryDelayMs = stepDelay)
        }

        val insideBurst = windowStart > 0L && (now - windowStart) <= BURST_WINDOW_MS
        if (!insideBurst) {
            prefs.edit()
                .putLong("${reminderId}_windowStart", now)
                .putLong("${reminderId}_lastDismiss", now)
                .putInt("${reminderId}_burstCount", 1)
                .commit()
            return RepostDecision(allowImmediate = true, retryDelayMs = 0L)
        }

        burstCount += 1
        if (burstCount <= MAX_IMMEDIATE_IN_WINDOW) {
            prefs.edit()
                .putLong("${reminderId}_lastDismiss", now)
                .putInt("${reminderId}_burstCount", burstCount)
                .commit()
            return RepostDecision(allowImmediate = true, retryDelayMs = 0L)
        }

        val stepDelay = BACKOFF_STEPS_MS[0]
        prefs.edit()
            .putLong("${reminderId}_lastDismiss", now)
            .putInt("${reminderId}_burstCount", burstCount)
            .putInt("${reminderId}_backoffLevel", 1)
            .putLong("${reminderId}_cooldownUntil", now + stepDelay)
            .commit()
        return RepostDecision(allowImmediate = false, retryDelayMs = stepDelay)
    }

    @Synchronized
    fun generationFor(context: Context, reminderId: String): Long {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getLong("${reminderId}_cancelGen", 0L)
    }

    @Synchronized
    fun clearOnResolution(context: Context, reminderId: String) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val nextGen = prefs.getLong("${reminderId}_cancelGen", 0L) + 1L
        prefs.edit()
            .remove("${reminderId}_windowStart")
            .remove("${reminderId}_lastDismiss")
            .remove("${reminderId}_burstCount")
            .remove("${reminderId}_cooldownUntil")
            .remove("${reminderId}_backoffLevel")
            .putLong("${reminderId}_cancelGen", nextGen)
            .commit()
    }

    @Synchronized
    fun postIfNotCancelled(
        context: Context,
        expectedGeneration: Long,
        payload: NotificationPayload,
    ): Boolean {
        if (generationFor(context, payload.reminderId) != expectedGeneration) {
            return false
        }
        TooDooNotificationHelper.postNotification(context, payload)
        return true
    }

    @Synchronized
    fun dispatchDueAlert(
        context: Context,
        expectedGeneration: Long,
        payload: NotificationPayload,
    ): Boolean {
        if (generationFor(context, payload.reminderId) != expectedGeneration) {
            return false
        }
        if (payload.alertMode == TooDooStorageKeys.ALERT_ALARM && !payload.silent) {
            TooDooAlarmPlaybackService.startAlarm(context, payload)
        } else {
            TooDooNotificationHelper.postNotification(context, payload)
        }
        return true
    }

    @Synchronized
    fun resetAllForTesting(context: Context) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().clear().commit()
    }
}
