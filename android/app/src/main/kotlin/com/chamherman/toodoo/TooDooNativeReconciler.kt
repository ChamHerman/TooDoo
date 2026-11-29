package com.chamherman.toodoo

import android.content.Context

/** Reconciles scheduled AlarmManager triggers against local SQLite, Quiet Hours, and Preferences. */
object TooDooNativeReconciler {
    fun reconcileScheduledTrigger(
        context: Context,
        store: TooDooNativeStore,
        reminderId: String,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
    ): NotificationPayload? {
        val reminder = store.loadReminder(reminderId)
        if (reminder == null ||
            reminder.state in setOf("completed", "archived", "deleted")
        ) {
            TooDooAlarmScheduler.cancelTrigger(context, reminderId)
            TooDooNotificationHelper.cancelNotification(context, reminderId)
            return null
        }

        val prefs = store.loadPreferences()
        val quietHours = store.loadQuietHours()

        return when (reminder.state) {
            "due" -> handleAlreadyDue(context, store, reminder, prefs, quietHours, nowMillis)
            "snoozed" -> {
                val until = reminder.snoozedUntilMillis ?: reminder.scheduledAtMillis
                if (until > nowMillis) {
                    scheduleTriggerForRow(context, reminder, prefs)
                    return null
                }
                triggerToDue(context, store, reminder, prefs, quietHours, nowMillis)
            }
            "scheduled" -> {
                if (reminder.scheduledAtMillis > nowMillis) {
                    scheduleTriggerForRow(context, reminder, prefs)
                    return null
                }
                triggerToDue(context, store, reminder, prefs, quietHours, nowMillis)
            }
            else -> null
        }
    }

    private fun triggerToDue(
        context: Context,
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
    ): NotificationPayload? {
        val inQuiet = quietHours.isActiveAt(nowMillis)
        if (inQuiet && reminder.alertMode == "normal") {
            when (quietHours.normalAndNagBehavior) {
                "defer_to_end" -> {
                    val wakeAt = quietHours.nextEndAfter(nowMillis)
                    val updated = if (reminder.state == "snoozed") {
                        reminder.copy(snoozedUntilMillis = wakeAt, updatedAtMillis = nowMillis)
                    } else {
                        reminder.copy(scheduledAtMillis = wakeAt, updatedAtMillis = nowMillis)
                    }
                    store.upsertReminder(updated)
                    scheduleTriggerForRow(context, updated, prefs)
                    return null
                }
                "skip" -> {
                    skipQuietTrigger(context, store, reminder, prefs, quietHours, nowMillis)
                    return null
                }
            }
        }

        val silentDelivery = isSilentDelivery(reminder.alertMode, quietHours, inQuiet)
        val alarmDowngraded =
            inQuiet && reminder.alertMode == "alarm" && quietHours.alarmBehavior == "downgrade_to_silent"
        val initialNextNagAt = computeInitialNextNagAt(reminder, quietHours, inQuiet, nowMillis)

        val rule = store.loadScheduleRule(reminder.id)
        if (reminder.kind == "recurring" && rule != null && reminder.state != "snoozed") {
            val firedSlot = reminder.scheduledAtMillis
            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                startSlotMillis = firedSlot,
                rule = rule,
                initialMissed = 1,
                initialIssued = rule.issuedOccurrences + 1,
                nowMillis = nowMillis,
            )
            store.recordOccurrenceFired(
                reminderId = reminder.id,
                scheduledForMillis = firedSlot,
                firedAtMillis = nowMillis,
                missedCount = progression.missedCount,
            )
            val updatedRule = rule.copy(issuedOccurrences = progression.issuedCount)
            val fired = reminder.copy(
                state = "due",
                snoozedUntilMillis = null,
                missedCount = progression.missedCount,
                scheduledAtMillis = firedSlot,
                nextOccurrenceAtMillis = progression.nextFutureMillis,
                nagsSentCount = 0,
                nextNagAtMillis = initialNextNagAt,
                alarmRinging = reminder.alertMode == "alarm" && !alarmDowngraded,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(fired, updatedRule)
            if (fired.nextOccurrenceAtMillis != null || fired.nextNagAtMillis != null) {
                scheduleTriggerForRow(context, fired, prefs)
            }
            return buildNotificationPayload(fired, prefs, silentDelivery)
        }

        val fired = reminder.copy(
            state = "due",
            snoozedUntilMillis = null,
            missedCount = if (reminder.missedCount > 0) reminder.missedCount else 1,
            nagsSentCount = 0,
            nextNagAtMillis = initialNextNagAt,
            alarmRinging = reminder.alertMode == "alarm" && !alarmDowngraded,
            updatedAtMillis = nowMillis,
        )
        store.upsertReminder(fired)
        if (fired.nextOccurrenceAtMillis != null || fired.nextNagAtMillis != null) {
            scheduleTriggerForRow(context, fired, prefs)
        }
        return buildNotificationPayload(fired, prefs, silentDelivery)
    }

    private fun handleAlreadyDue(
        context: Context,
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
    ): NotificationPayload? {
        val rule = store.loadScheduleRule(reminder.id)
        val nextOcc = reminder.nextOccurrenceAtMillis
        var current = reminder
        var payloadToPost: NotificationPayload? = null

        if (reminder.kind == "recurring" &&
            rule != null &&
            rule.anchorMode == "fixed_clock" &&
            nextOcc != null &&
            nextOcc <= nowMillis
        ) {
            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                startSlotMillis = nextOcc,
                rule = rule,
                initialMissed = reminder.missedCount + 1,
                initialIssued = rule.issuedOccurrences + 1,
                nowMillis = nowMillis,
            )
            store.findOpenOccurrence(reminder.id)?.let { open ->
                store.upsertOccurrence(open.copy(missedCount = progression.missedCount))
            }
            current = reminder.copy(
                missedCount = progression.missedCount,
                nextOccurrenceAtMillis = progression.nextFutureMillis,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(current, rule.copy(issuedOccurrences = progression.issuedCount))
            val silent = isSilentDelivery(current.alertMode, quietHours, quietHours.isActiveAt(nowMillis))
            payloadToPost = buildNotificationPayload(current, prefs, silent)
        }

        val nagMinutes = current.followUpNagMinutes
        val nextNag = current.nextNagAtMillis
        if (nagMinutes != null &&
            nextNag != null &&
            nextNag <= nowMillis &&
            current.nagsSentCount < current.followUpNagMaxCount
        ) {
            if (quietHours.isActiveAt(nowMillis)) {
                val deferredNag = quietHours.nextEndAfter(nowMillis)
                current = current.copy(nextNagAtMillis = deferredNag, updatedAtMillis = nowMillis)
                store.upsertReminder(current)
            } else {
                val nextCount = current.nagsSentCount + 1
                val hasMore = nextCount < current.followUpNagMaxCount
                val followingNag = if (hasMore) nowMillis + nagMinutes * 60_000L else null
                current = current.copy(
                    nagsSentCount = nextCount,
                    nextNagAtMillis = followingNag,
                    updatedAtMillis = nowMillis,
                )
                store.upsertReminder(current)
                payloadToPost = payloadToPost ?: buildNotificationPayload(
                    current.copy(alertMode = "normal"),
                    prefs,
                    silent = false,
                )
            }
        }

        if (current.nextOccurrenceAtMillis != null || current.nextNagAtMillis != null) {
            scheduleTriggerForRow(context, current, prefs)
        }
        return payloadToPost
    }

    private fun skipQuietTrigger(
        context: Context,
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
    ) {
        val rule = store.loadScheduleRule(reminder.id)
        if (reminder.kind == "recurring" && rule != null) {
            val initialIssued = if (reminder.state == "snoozed") rule.issuedOccurrences else rule.issuedOccurrences + 1
            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                startSlotMillis = reminder.nextOccurrenceAtMillis ?: reminder.scheduledAtMillis,
                rule = rule,
                initialMissed = 0,
                initialIssued = initialIssued,
                nowMillis = nowMillis,
                quietHours = quietHours,
            )
            if (progression.nextFutureMillis == null) {
                store.upsertReminder(
                    reminder.copy(state = "completed", snoozedUntilMillis = null, nextOccurrenceAtMillis = null, alarmRinging = false, updatedAtMillis = nowMillis),
                    rule.copy(issuedOccurrences = progression.issuedCount),
                )
                TooDooAlarmScheduler.cancelTrigger(context, reminder.id)
                return
            }
            val updated = reminder.copy(
                state = "scheduled",
                scheduledAtMillis = progression.nextFutureMillis,
                snoozedUntilMillis = null,
                nextOccurrenceAtMillis = null,
                alarmRinging = false,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(updated, rule.copy(issuedOccurrences = progression.issuedCount))
            scheduleTriggerForRow(context, updated, prefs)
            return
        }
        store.upsertReminder(
            reminder.copy(state = "completed", snoozedUntilMillis = null, alarmRinging = false, updatedAtMillis = nowMillis),
        )
        TooDooAlarmScheduler.cancelTrigger(context, reminder.id)
    }

    private fun computeInitialNextNagAt(
        reminder: NativeReminderRow,
        quietHours: NativeQuietHoursConfig,
        inQuiet: Boolean,
        nowMillis: Long,
    ): Long? {
        val intervalMin = reminder.followUpNagMinutes ?: return null
        if (reminder.followUpNagMaxCount <= 0) return null
        if (inQuiet && quietHours.normalAndNagBehavior != "skip") {
            return quietHours.nextEndAfter(nowMillis)
        }
        return nowMillis + intervalMin * 60_000L
    }

    private fun isSilentDelivery(
        alertMode: String,
        quietHours: NativeQuietHoursConfig,
        inQuiet: Boolean,
    ): Boolean {
        if (!inQuiet) return false
        return if (alertMode == "alarm") {
            quietHours.alarmBehavior == "downgrade_to_silent"
        } else {
            quietHours.normalAndNagBehavior == "post_silently_and_pause_nags"
        }
    }

    fun scheduleTriggerForRow(
        context: Context,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
    ) {
        TooDooAlarmScheduler.scheduleTrigger(
            context,
            TriggerRequest(
                reminderId = reminder.id,
                title = reminder.title,
                triggerAtMillis = reminder.nextTriggerAtMillis,
                alertMode = reminder.alertMode,
                sticky = reminder.sticky,
                chimeId = prefs.selectedChime,
                vibrationOnly = prefs.vibrationOnly,
                maskOnLockScreen = prefs.maskLockScreen,
            ),
        )
    }

    fun buildNotificationPayload(
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        silent: Boolean,
    ): NotificationPayload = NotificationPayload(
        reminderId = reminder.id,
        title = reminder.title,
        alertMode = reminder.alertMode,
        sticky = reminder.sticky,
        missedCount = if (reminder.missedCount > 0) reminder.missedCount else 1,
        silent = silent,
        maskOnLockScreen = prefs.maskLockScreen,
        lockScreenTitle = TooDooContract.DEFAULT_LOCK_SCREEN_TITLE,
        chimeId = prefs.selectedChime,
        vibrationOnly = prefs.vibrationOnly,
    )
}
