package com.chamherman.toodoo

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Schedules exact, fallback, and delayed Sticky recovery AlarmManager triggers cleanly. */
object TooDooAlarmScheduler {
    private const val ALARM_REQUEST_CODE = 2001
    private const val STICKY_RECOVER_REQUEST_CODE = 2002

    private fun buildTriggerIntent(context: Context, reminderId: String): Intent =
        Intent(context, AlarmTriggerReceiver::class.java).apply {
            action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
            data = TooDooContract.reminderDataUri(reminderId)
            identifier = reminderId
        }

    private fun buildStickyRecoverIntent(context: Context, reminderId: String): Intent =
        Intent(context, StickyDismissedReceiver::class.java).apply {
            action = StickyDismissedReceiver.ACTION_STICKY_RECOVER
            data = TooDooContract.reminderDataUri(reminderId)
            identifier = reminderId
            putExtra(TooDooContract.EXTRA_REMINDER_ID, reminderId)
        }

    fun scheduleTrigger(context: Context, request: TriggerRequest): Boolean {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val triggerIntent = buildTriggerIntent(context, request.reminderId).apply {
            request.toNotificationPayload().writeExtras(this)
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            ALARM_REQUEST_CODE,
            triggerIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        if (alarmManager.canScheduleExactAlarms()) {
            try {
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    request.triggerAtMillis,
                    pendingIntent,
                )
                return true
            } catch (_: SecurityException) {
                // Fall back gracefully if exact alarm permission is revoked concurrently.
            }
        }

        alarmManager.setAndAllowWhileIdle(
            AlarmManager.RTC_WAKEUP,
            request.triggerAtMillis,
            pendingIntent,
        )
        return false
    }

    fun scheduleStickyRecover(context: Context, reminderId: String, triggerAtMillis: Long) {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            STICKY_RECOVER_REQUEST_CODE,
            buildStickyRecoverIntent(context, reminderId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        alarmManager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMillis, pendingIntent)
    }

    fun cancelStickyRecover(context: Context, reminderId: String) {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            STICKY_RECOVER_REQUEST_CODE,
            buildStickyRecoverIntent(context, reminderId),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )
        if (pendingIntent != null) {
            alarmManager.cancel(pendingIntent)
            pendingIntent.cancel()
        }
    }

    fun cancelTrigger(context: Context, reminderId: String) {
        cancelStickyRecover(context, reminderId)
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            ALARM_REQUEST_CODE,
            buildTriggerIntent(context, reminderId),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )
        if (pendingIntent != null) {
            alarmManager.cancel(pendingIntent)
            pendingIntent.cancel()
        }
    }
}

/** Receives AlarmManager trigger broadcasts, reconciles local SQLite, and posts Due alerts. */
class AlarmTriggerReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val fallbackPayload = NotificationPayload.fromIntent(intent) ?: return
        TooDooBackgroundRunner.runAsync(this) {
            val startGen = TooDooStickyGuard.generationFor(context, fallbackPayload.reminderId)
            val store = TooDooNativeStore.openIfExists(context)
            val payloadToPost = if (store != null) {
                store.use { s ->
                    TooDooNativeReconciler.reconcileScheduledTrigger(
                        context = context,
                        store = s,
                        reminderId = fallbackPayload.reminderId,
                    )
                }
            } else {
                fallbackPayload
            }
            if (payloadToPost != null) {
                if (payloadToPost.alertMode == TooDooStorageKeys.ALERT_ALARM && !payloadToPost.silent) {
                    if (TooDooStickyGuard.generationFor(context, payloadToPost.reminderId) == startGen) {
                        TooDooAlarmPlaybackService.startAlarm(context, payloadToPost)
                    }
                } else {
                    TooDooStickyGuard.postIfNotCancelled(context, startGen, payloadToPost)
                }
            }
            if (store != null) {
                TooDooNativeSyncBus.notifyDatabaseChanged()
            }
        }
    }

    companion object {
        const val ACTION_ALARM_TRIGGER = "com.chamherman.toodoo.action.ALARM_TRIGGER"
    }
}
