package com.chamherman.toodoo

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Handles swipe / "Clear All" dismissals and deferred anti-loop Sticky recovery silently via SQLite. */
class StickyDismissedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: return
        val isDelayedRecover = intent.action == ACTION_STICKY_RECOVER

        TooDooBackgroundRunner.runAsync(this) {
            val startGen = TooDooStickyGuard.generationFor(context, reminderId)
            val store = TooDooNativeStore.openIfExists(context) ?: return@runAsync
            val repostPayload = store.use { s ->
                val reminder = s.loadReminder(reminderId)
                if (reminder == null ||
                    reminder.state != TooDooStorageKeys.STATE_DUE ||
                    !reminder.sticky
                ) {
                    TooDooStickyGuard.clearOnResolution(context, reminderId)
                    return@use null
                }

                if (!isDelayedRecover) {
                    val decision = TooDooStickyGuard.evaluateSwipeRepost(context, reminderId)
                    if (!decision.allowImmediate) {
                        TooDooAlarmScheduler.scheduleStickyRecover(
                            context = context,
                            reminderId = reminderId,
                            triggerAtMillis = TooDooClockProvider.nowMillis() + decision.retryDelayMs,
                        )
                        return@use null
                    }
                }

                val prefs = s.loadPreferences()
                TooDooNativeReconciler.buildNotificationPayload(
                    reminder = reminder,
                    prefs = prefs,
                    silent = true,
                )
            } ?: return@runAsync

            TooDooStickyGuard.postIfNotCancelled(context, startGen, repostPayload)
        }
    }

    companion object {
        const val ACTION_STICKY_DISMISSED = "com.chamherman.toodoo.action.STICKY_DISMISSED"
        const val ACTION_STICKY_RECOVER = "com.chamherman.toodoo.action.STICKY_RECOVER"
    }
}
