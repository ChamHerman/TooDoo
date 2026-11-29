package com.chamherman.toodoo

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat

/** Builds and posts low-glare, privacy-aware Android notifications for Due Reminders. */
object TooDooNotificationHelper {
    private const val REDACTED_TEXT = "1 Reminder Due"

    fun notificationIdFor(reminderId: String): Int {
        val positive = reminderId.hashCode() and 0x7FFFFFFF
        return if (positive == 0) 1 else positive
    }

    fun ensureChannels(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val normalChannel = NotificationChannel(
            TooDooContract.CHANNEL_NORMAL,
            "Reminders",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Scheduled Reminders and Follow-Up Nags"
        }
        val alarmChannel = NotificationChannel(
            TooDooContract.CHANNEL_ALARM,
            "Urgent Alarms",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "High-priority Alarm-mode Reminders"
            lockscreenVisibility = Notification.VISIBILITY_PRIVATE
        }
        manager.createNotificationChannel(normalChannel)
        manager.createNotificationChannel(alarmChannel)
    }

    fun buildDueNotification(context: Context, payload: NotificationPayload): Notification {
        ensureChannels(context)
        val isAlarm = payload.alertMode == "alarm"
        val channelId = if (isAlarm) TooDooContract.CHANNEL_ALARM else TooDooContract.CHANNEL_NORMAL
        val contentTitle = if (payload.missedCount > 1) {
            "TooDoo · Missed x${payload.missedCount}"
        } else {
            "TooDoo"
        }
        val tapIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(TooDooContract.EXTRA_REMINDER_ID, payload.reminderId)
        }
        val tapPendingIntent = PendingIntent.getActivity(
            context,
            notificationIdFor(payload.reminderId),
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle(contentTitle)
            .setContentText(payload.title)
            .setContentIntent(tapPendingIntent)
            .setAutoCancel(!payload.sticky)
            .setOngoing(payload.sticky)
            .setSilent(payload.silent)
            .setPriority(
                if (isAlarm) NotificationCompat.PRIORITY_HIGH else NotificationCompat.PRIORITY_DEFAULT,
            )
            .setCategory(
                if (isAlarm) NotificationCompat.CATEGORY_ALARM else NotificationCompat.CATEGORY_REMINDER,
            )

        if (payload.maskOnLockScreen) {
            val publicVersion = NotificationCompat.Builder(context, channelId)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle("TooDoo")
                .setContentText(REDACTED_TEXT)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .build()
            builder
                .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion)
        } else {
            builder.setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
        }

        return builder.build()
    }

    fun postNotification(context: Context, payload: NotificationPayload) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(notificationIdFor(payload.reminderId), buildDueNotification(context, payload))
    }

    fun cancelNotification(context: Context, reminderId: String) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(notificationIdFor(reminderId))
    }
}
