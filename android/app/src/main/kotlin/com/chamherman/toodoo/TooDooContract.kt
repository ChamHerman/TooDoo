package com.chamherman.toodoo

import android.content.Intent
import android.net.Uri

/** Shared storage keys matching Flutter domain enums and SQLite v5 columns. */
object TooDooStorageKeys {
    const val KIND_RECURRING = "recurring"

    const val STATE_SCHEDULED = "scheduled"
    const val STATE_DUE = "due"
    const val STATE_SNOOZED = "snoozed"
    const val STATE_COMPLETED = "completed"
    const val STATE_ARCHIVED = "archived"
    const val STATE_DELETED = "deleted"

    const val ALERT_NORMAL = "normal"
    const val ALERT_ALARM = "alarm"

    const val ANCHOR_FIXED_CLOCK = "fixed_clock"
    const val TZ_WALL_CLOCK = "wall_clock"

    const val QUIET_ALARM_DOWNGRADE = "downgrade_to_silent"
    const val QUIET_NORMAL_POST_SILENT_PAUSE = "post_silently_and_pause_nags"
    const val QUIET_NORMAL_DEFER_TO_END = "defer_to_end"
    const val QUIET_NORMAL_SKIP = "skip"
}

/** Shared platform channel, notification, and Intent constants for TooDoo Android. */
object TooDooContract {
    const val CHANNEL_NAME = "com.chamherman.toodoo/platform"
    const val SECURE_STORAGE_CHANNEL_NAME = "com.chamherman.toodoo/secure_storage"
    const val SPEECH_CHANNEL_NAME = "com.chamherman.toodoo/speech"

    const val CHANNEL_NORMAL = "toodoo_normal"
    const val CHANNEL_NORMAL_VIBRATE = "toodoo_normal_vibrate"
    const val CHANNEL_ALARM = "toodoo_alarm"
    const val CHANNEL_ALARM_VIBRATE = "toodoo_alarm_vibrate"
    const val CHANNEL_SILENT = "toodoo_silent"

    const val DUE_NOTIFICATION_ID = 1001
    const val DEFAULT_LOCK_SCREEN_TITLE = "1 Reminder Due"

    const val EXTRA_REMINDER_ID = "com.chamherman.toodoo.extra.REMINDER_ID"
    const val EXTRA_TITLE = "com.chamherman.toodoo.extra.TITLE"
    const val EXTRA_ALERT_MODE = "com.chamherman.toodoo.extra.ALERT_MODE"
    const val EXTRA_STICKY = "com.chamherman.toodoo.extra.STICKY"
    const val EXTRA_MISSED_COUNT = "com.chamherman.toodoo.extra.MISSED_COUNT"
    const val EXTRA_SILENT = "com.chamherman.toodoo.extra.SILENT"
    const val EXTRA_MASK_LOCK_SCREEN = "com.chamherman.toodoo.extra.MASK_LOCK_SCREEN"
    const val EXTRA_LOCK_SCREEN_TITLE = "com.chamherman.toodoo.extra.LOCK_SCREEN_TITLE"
    const val EXTRA_CHIME_ID = "com.chamherman.toodoo.extra.CHIME_ID"
    const val EXTRA_VIBRATION_ONLY = "com.chamherman.toodoo.extra.VIBRATION_ONLY"

    /** Builds a collision-free URI so Intent.filterEquals keeps PendingIntents distinct per reminder. */
    fun reminderDataUri(reminderId: String): Uri =
        Uri.Builder()
            .scheme("toodoo")
            .authority("reminder")
            .appendPath(reminderId)
            .build()

    fun requireReminderId(raw: Any?): String {
        val id = (raw as? String)?.trim()
        if (id.isNullOrEmpty()) {
            throw IllegalArgumentException("reminderId required")
        }
        return id
    }
}

/** Parsed trigger registration request sent from Flutter's ReminderCoordinator. */
data class TriggerRequest(
    val reminderId: String,
    val title: String,
    val triggerAtMillis: Long,
    val alertMode: String,
    val sticky: Boolean,
    val chimeId: String,
    val vibrationOnly: Boolean,
    val maskOnLockScreen: Boolean,
) {
    fun toNotificationPayload(): NotificationPayload = NotificationPayload(
        reminderId = reminderId,
        title = title.ifBlank { "Reminder Due" },
        alertMode = alertMode,
        sticky = sticky,
        missedCount = 1,
        silent = false,
        maskOnLockScreen = maskOnLockScreen,
        lockScreenTitle = TooDooContract.DEFAULT_LOCK_SCREEN_TITLE,
        chimeId = chimeId,
        vibrationOnly = vibrationOnly,
    )

    companion object {
        fun fromMap(args: Map<*, *>): TriggerRequest = TriggerRequest(
            reminderId = TooDooContract.requireReminderId(args["reminderId"]),
            title = (args["title"] as? String).orEmpty().trim(),
            triggerAtMillis = (args["triggerAtMillis"] as? Number)?.toLong()
                ?: throw IllegalArgumentException("triggerAtMillis required"),
            alertMode = (args["alertMode"] as? String) ?: TooDooStorageKeys.ALERT_NORMAL,
            sticky = (args["sticky"] as? Boolean) ?: false,
            chimeId = (args["chimeId"] as? String) ?: "classic_beep",
            vibrationOnly = (args["vibrationOnly"] as? Boolean) ?: false,
            maskOnLockScreen = (args["maskOnLockScreen"] as? Boolean) ?: false,
        )
    }
}

/** Parsed Due alert payload for notification display and lock-screen privacy. */
data class NotificationPayload(
    val reminderId: String,
    val title: String,
    val alertMode: String,
    val sticky: Boolean,
    val missedCount: Int,
    val silent: Boolean,
    val maskOnLockScreen: Boolean,
    val lockScreenTitle: String,
    val chimeId: String,
    val vibrationOnly: Boolean,
) {
    fun writeExtras(intent: Intent) {
        intent.putExtra(TooDooContract.EXTRA_REMINDER_ID, reminderId)
        intent.putExtra(TooDooContract.EXTRA_TITLE, title)
        intent.putExtra(TooDooContract.EXTRA_ALERT_MODE, alertMode)
        intent.putExtra(TooDooContract.EXTRA_STICKY, sticky)
        intent.putExtra(TooDooContract.EXTRA_MISSED_COUNT, missedCount)
        intent.putExtra(TooDooContract.EXTRA_SILENT, silent)
        intent.putExtra(TooDooContract.EXTRA_MASK_LOCK_SCREEN, maskOnLockScreen)
        intent.putExtra(TooDooContract.EXTRA_LOCK_SCREEN_TITLE, lockScreenTitle)
        intent.putExtra(TooDooContract.EXTRA_CHIME_ID, chimeId)
        intent.putExtra(TooDooContract.EXTRA_VIBRATION_ONLY, vibrationOnly)
    }

    companion object {
        fun fromMap(args: Map<*, *>): NotificationPayload {
            val reminderId = TooDooContract.requireReminderId(args["reminderId"])
            val rawTitle = (args["title"] as? String).orEmpty().trim()
            val rawRedacted = (args["lockScreenTitle"] as? String).orEmpty().trim()
            return NotificationPayload(
                reminderId = reminderId,
                title = rawTitle.ifEmpty { "Reminder Due" },
                alertMode = (args["alertMode"] as? String) ?: TooDooStorageKeys.ALERT_NORMAL,
                sticky = (args["sticky"] as? Boolean) ?: false,
                missedCount = ((args["missedCount"] as? Number)?.toInt() ?: 1).coerceAtLeast(1),
                silent = (args["silent"] as? Boolean) ?: false,
                maskOnLockScreen = (args["maskOnLockScreen"] as? Boolean) ?: false,
                lockScreenTitle = rawRedacted.ifEmpty { TooDooContract.DEFAULT_LOCK_SCREEN_TITLE },
                chimeId = (args["chimeId"] as? String) ?: "classic_beep",
                vibrationOnly = (args["vibrationOnly"] as? Boolean) ?: false,
            )
        }

        fun fromIntent(intent: Intent): NotificationPayload? {
            val id = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: return null
            val rawTitle = intent.getStringExtra(TooDooContract.EXTRA_TITLE).orEmpty().trim()
            val rawRedacted =
                intent.getStringExtra(TooDooContract.EXTRA_LOCK_SCREEN_TITLE).orEmpty().trim()
            return NotificationPayload(
                reminderId = id,
                title = rawTitle.ifEmpty { "Reminder Due" },
                alertMode = intent.getStringExtra(TooDooContract.EXTRA_ALERT_MODE)
                    ?: TooDooStorageKeys.ALERT_NORMAL,
                sticky = intent.getBooleanExtra(TooDooContract.EXTRA_STICKY, false),
                missedCount = intent.getIntExtra(TooDooContract.EXTRA_MISSED_COUNT, 1).coerceAtLeast(1),
                silent = intent.getBooleanExtra(TooDooContract.EXTRA_SILENT, false),
                maskOnLockScreen =
                    intent.getBooleanExtra(TooDooContract.EXTRA_MASK_LOCK_SCREEN, false),
                lockScreenTitle =
                    rawRedacted.ifEmpty { TooDooContract.DEFAULT_LOCK_SCREEN_TITLE },
                chimeId = intent.getStringExtra(TooDooContract.EXTRA_CHIME_ID) ?: "classic_beep",
                vibrationOnly = intent.getBooleanExtra(TooDooContract.EXTRA_VIBRATION_ONLY, false),
            )
        }
    }
}
