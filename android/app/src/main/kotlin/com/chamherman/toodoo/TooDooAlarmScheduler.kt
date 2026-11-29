package com.chamherman.toodoo

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Schedules exact or graceful fallback AlarmManager triggers without Play-banned permissions. */
object TooDooAlarmScheduler {
    private const val ALARM_REQUEST_CODE = 2001

    private fun buildTriggerIntent(context: Context, reminderId: String): Intent =
        Intent(context, AlarmTriggerReceiver::class.java).apply {
            action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
            data = TooDooContract.reminderDataUri(reminderId)
            identifier = reminderId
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

    fun cancelTrigger(context: Context, reminderId: String) {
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

/**
 * Receives AlarmManager trigger broadcasts and presents Due notifications.
 * Direct SQLite Quiet Hours reconciliation while cold-killed lands in Ticket #11.
 */
class AlarmTriggerReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val payload = NotificationPayload.fromIntent(intent) ?: return
        TooDooNotificationHelper.postNotification(context, payload)
    }

    companion object {
        const val ACTION_ALARM_TRIGGER = "com.chamherman.toodoo.action.ALARM_TRIGGER"
    }
}
