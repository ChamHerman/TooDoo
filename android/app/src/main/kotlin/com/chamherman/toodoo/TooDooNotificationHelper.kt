package com.chamherman.toodoo

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat

/** Builds, posts, and cleanly cancels low-glare, privacy-aware Android notifications. */
object TooDooNotificationHelper {
    private const val STICKY_DISMISS_REQUEST_CODE = 2003

    @Volatile
    private var initializedPackage: String? = null

    fun resetChannelCacheForTesting() {
        initializedPackage = null
    }

    fun ensureChannels(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (initializedPackage == context.packageName &&
            manager.getNotificationChannel(TooDooContract.CHANNEL_SILENT) != null
        ) {
            return
        }

        val channels = listOf(
            NotificationChannel(
                TooDooContract.CHANNEL_NORMAL,
                "Reminders",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Scheduled Reminders and Follow-Up Nags"
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
            NotificationChannel(
                TooDooContract.CHANNEL_NORMAL_VIBRATE,
                "Reminders (Vibrate Only)",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = "Vibration-only Reminders and Follow-Up Nags"
                setSound(null, null)
                enableVibration(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
            NotificationChannel(
                TooDooContract.CHANNEL_ALARM,
                "Loud Alarms",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Loud Alarm-mode Reminders"
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
            NotificationChannel(
                TooDooContract.CHANNEL_ALARM_VIBRATE,
                "Loud Alarms (Vibrate Only)",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = "Vibration-only Alarm-mode Reminders"
                setSound(null, null)
                enableVibration(true)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
            NotificationChannel(
                TooDooContract.CHANNEL_SILENT,
                "Silent Sticky & Quiet Alerts",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "Silent Sticky recovery and Quiet Hours downgraded notifications"
                setSound(null, null)
                enableVibration(false)
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            },
        )
        channels.forEach { manager.createNotificationChannel(it) }
        initializedPackage = context.packageName
    }

    fun channelIdFor(
        alertMode: String,
        vibrationOnly: Boolean,
        silent: Boolean = false,
    ): String {
        if (silent) {
            return TooDooContract.CHANNEL_SILENT
        }
        val isAlarm = alertMode == TooDooStorageKeys.ALERT_ALARM
        return when {
            isAlarm && vibrationOnly -> TooDooContract.CHANNEL_ALARM_VIBRATE
            isAlarm -> TooDooContract.CHANNEL_ALARM
            vibrationOnly -> TooDooContract.CHANNEL_NORMAL_VIBRATE
            else -> TooDooContract.CHANNEL_NORMAL
        }
    }

    private fun buildDeleteIntent(context: Context, reminderId: String): Intent =
        Intent(context, StickyDismissedReceiver::class.java).apply {
            action = StickyDismissedReceiver.ACTION_STICKY_DISMISSED
            data = TooDooContract.reminderDataUri(reminderId)
            identifier = reminderId
            putExtra(TooDooContract.EXTRA_REMINDER_ID, reminderId)
        }

    fun buildDueNotification(context: Context, payload: NotificationPayload): Notification {
        ensureChannels(context)
        val isAlarm = payload.alertMode == TooDooStorageKeys.ALERT_ALARM
        val channelId = channelIdFor(
            alertMode = payload.alertMode,
            vibrationOnly = payload.vibrationOnly,
            silent = payload.silent,
        )
        val contentTitle = if (payload.missedCount > 1) {
            "TooDoo · Missed ×${payload.missedCount}"
        } else {
            "TooDoo"
        }

        val tapIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            data = TooDooContract.reminderDataUri(payload.reminderId)
            identifier = payload.reminderId
            putExtra(TooDooContract.EXTRA_REMINDER_ID, payload.reminderId)
        }
        val tapPendingIntent = PendingIntent.getActivity(
            context,
            TooDooContract.DUE_NOTIFICATION_ID,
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
            // Keep each silent reminder in its own group so AndroidX setSilent(true) does not merge into "silent".
            .setGroup("toodoo_${payload.reminderId}")
            .setSilent(payload.silent)
            .setOnlyAlertOnce(payload.silent)
            .setPriority(
                when {
                    payload.silent -> NotificationCompat.PRIORITY_LOW
                    isAlarm -> NotificationCompat.PRIORITY_HIGH
                    else -> NotificationCompat.PRIORITY_DEFAULT
                },
            )
            .setCategory(
                if (isAlarm) NotificationCompat.CATEGORY_ALARM else NotificationCompat.CATEGORY_REMINDER,
            )

        if (payload.sticky) {
            val deletePendingIntent = PendingIntent.getBroadcast(
                context,
                STICKY_DISMISS_REQUEST_CODE,
                buildDeleteIntent(context, payload.reminderId),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            builder.setDeleteIntent(deletePendingIntent)
        }

        if (payload.maskOnLockScreen) {
            val publicVersion = NotificationCompat.Builder(context, channelId)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle("TooDoo")
                .setContentText(payload.lockScreenTitle)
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
        manager.notify(
            payload.reminderId,
            TooDooContract.DUE_NOTIFICATION_ID,
            buildDueNotification(context, payload),
        )
    }

    fun cancelNotification(context: Context, reminderId: String) {
        TooDooStickyGuard.clearOnResolution(context, reminderId)
        TooDooAlarmScheduler.cancelStickyRecover(context, reminderId)
        PendingIntent.getBroadcast(
            context,
            STICKY_DISMISS_REQUEST_CODE,
            buildDeleteIntent(context, reminderId),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )?.cancel()
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancel(reminderId, TooDooContract.DUE_NOTIFICATION_ID)
    }
}
