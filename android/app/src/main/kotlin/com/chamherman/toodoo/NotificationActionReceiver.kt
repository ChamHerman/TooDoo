package com.chamherman.toodoo

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Executes Done, +15m, +1h, and Stop shade actions natively via goAsync() without launching the UI. */
class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: return
        val action = intent.action ?: return

        TooDooBackgroundRunner.runAsync(this) {
            when (action) {
                ACTION_STOP_ALARM -> handleStopAlarm(context, reminderId)
                ACTION_DONE -> resolveAndReschedule(context, reminderId) { store ->
                    TooDooNativeReconciler.completeFromShade(context, store, reminderId)
                }
                ACTION_SNOOZE_15M -> resolveAndReschedule(context, reminderId) { store ->
                    TooDooNativeReconciler.snoozeFromShade(context, store, reminderId, 15 * 60_000L)
                }
                ACTION_SNOOZE_1H -> resolveAndReschedule(context, reminderId) { store ->
                    TooDooNativeReconciler.snoozeFromShade(context, store, reminderId, 60 * 60_000L)
                }
            }
        }
    }

    private fun handleStopAlarm(context: Context, reminderId: String) {
        TooDooAlarmPlaybackService.stopReminder(context, reminderId)
        val startGen = TooDooStickyGuard.generationFor(context, reminderId)
        val store = TooDooNativeStore.openIfExists(context) ?: return
        val silentPayload = store.use { s ->
            TooDooNativeReconciler.silenceAlarmAfterTimeout(
                context = context,
                store = s,
                reminderId = reminderId,
            )
        }
        if (silentPayload != null) {
            TooDooStickyGuard.postIfNotCancelled(context, startGen, silentPayload)
        }
        TooDooNativeSyncBus.notifyDatabaseChanged()
    }

    private fun resolveAndReschedule(
        context: Context,
        reminderId: String,
        mutate: (TooDooNativeStore) -> Unit,
    ) {
        TooDooAlarmPlaybackService.stopReminder(context, reminderId)
        TooDooNotificationHelper.cancelNotification(context, reminderId)
        TooDooAlarmScheduler.cancelTrigger(context, reminderId)

        val store = TooDooNativeStore.openIfExists(context) ?: return
        store.use(mutate)
        TooDooNativeSyncBus.notifyDatabaseChanged()
    }

    companion object {
        const val ACTION_DONE = "com.chamherman.toodoo.action.SHADE_DONE"
        const val ACTION_SNOOZE_15M = "com.chamherman.toodoo.action.SHADE_SNOOZE_15M"
        const val ACTION_SNOOZE_1H = "com.chamherman.toodoo.action.SHADE_SNOOZE_1H"
        const val ACTION_STOP_ALARM = "com.chamherman.toodoo.action.SHADE_STOP_ALARM"
    }
}
