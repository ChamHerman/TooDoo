package com.chamherman.toodoo

import android.content.Context
import android.content.Intent
import java.time.Instant
import java.time.ZoneId
import java.util.UUID

private data class ReconcilePlan(
    val postPayload: NotificationPayload? = null,
    val nextTriggerReminder: NativeReminderRow? = null,
    val prefs: NativePreferences = NativePreferences(),
    val cancelAllForReminder: Boolean = false,
)

/** Atomically reconciles AlarmManager triggers against SQLite, timezone offset, Quiet Hours, and Preferences. */
object TooDooNativeReconciler {
    fun reconcileScheduledTrigger(
        context: Context,
        store: TooDooNativeStore,
        reminderId: String,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
        zoneId: ZoneId = ZoneId.systemDefault(),
        allowForegroundAlarm: Boolean = true,
    ): NotificationPayload? {
        val plan = store.runInTransaction {
            val rawReminder = store.loadReminder(reminderId)
            if (rawReminder == null || isTerminalState(rawReminder.state)) {
                return@runInTransaction ReconcilePlan(cancelAllForReminder = true)
            }

            val prefs = store.loadPreferences()
            val quietHours = store.loadQuietHours()
            val tzSync = applyTimezoneAnchorIfNeeded(store, rawReminder, nowMillis, zoneId)
            val reminder = tzSync.reminder
            if (tzSync.rescheduleOnly) {
                return@runInTransaction ReconcilePlan(nextTriggerReminder = reminder, prefs = prefs)
            }

            when (reminder.state) {
                TooDooStorageKeys.STATE_DUE ->
                    reconcileAlreadyDue(store, reminder, prefs, quietHours, nowMillis, zoneId)
                TooDooStorageKeys.STATE_SNOOZED ->
                    reconcileSnoozed(store, reminder, prefs, quietHours, nowMillis, zoneId, allowForegroundAlarm)
                TooDooStorageKeys.STATE_SCHEDULED -> {
                    if (reminder.scheduledAtMillis > nowMillis) {
                        ReconcilePlan(nextTriggerReminder = reminder, prefs = prefs)
                    } else {
                        triggerScheduledOrSnoozed(
                            store = store,
                            reminder = reminder,
                            prefs = prefs,
                            quietHours = quietHours,
                            nowMillis = nowMillis,
                            zoneId = zoneId,
                            allowForegroundAlarm = allowForegroundAlarm,
                        )
                    }
                }
                else -> ReconcilePlan()
            }
        }

        return applyPlanPostTransaction(context, reminderId, plan, nowMillis)
    }

    private data class TimezoneSyncResult(
        val reminder: NativeReminderRow,
        val rescheduleOnly: Boolean,
    )

    private fun applyTimezoneAnchorIfNeeded(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        nowMillis: Long,
        zoneId: ZoneId,
    ): TimezoneSyncResult {
        val currentOffsetMinutes = zoneId.rules.getOffset(Instant.ofEpochMilli(nowMillis)).totalSeconds / 60
        if (reminder.utcOffsetMinutes == currentOffsetMinutes) {
            return TimezoneSyncResult(reminder, rescheduleOnly = false)
        }
        val rule = store.loadScheduleRule(reminder.id)
        if (reminder.timezoneAnchor != TooDooStorageKeys.TZ_WALL_CLOCK) {
            val updated = reminder.copy(utcOffsetMinutes = currentOffsetMinutes, updatedAtMillis = nowMillis)
            store.upsertReminder(updated)
            return TimezoneSyncResult(updated, rescheduleOnly = false)
        }

        val deltaMs = (currentOffsetMinutes - reminder.utcOffsetMinutes) * 60_000L
        val updatedRule = rule?.endAtMillis?.let { rule.copy(endAtMillis = it - deltaMs) }
        val updated = reminder.copy(
            scheduledAtMillis = reminder.scheduledAtMillis - deltaMs,
            nextOccurrenceAtMillis = reminder.nextOccurrenceAtMillis?.let { it - deltaMs },
            utcOffsetMinutes = currentOffsetMinutes,
            updatedAtMillis = nowMillis,
        )
        store.upsertReminder(updated, updatedRule)
        val shouldDeferUntilAdjustedTime =
            updated.state == TooDooStorageKeys.STATE_SCHEDULED && updated.scheduledAtMillis > nowMillis
        return TimezoneSyncResult(updated, rescheduleOnly = shouldDeferUntilAdjustedTime)
    }

    private fun reconcileSnoozed(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
        allowForegroundAlarm: Boolean,
    ): ReconcilePlan {
        val snoozeElapsed =
            reminder.snoozedUntilMillis != null && reminder.snoozedUntilMillis <= nowMillis
        val coalesced = coalesceRecurring(
            store = store,
            reminder = reminder,
            quietHours = quietHours,
            nowMillis = nowMillis,
            zoneId = zoneId,
        )
        val current = coalesced.updatedReminder
        if (!snoozeElapsed) {
            return ReconcilePlan(
                nextTriggerReminder = current.takeIf { it.nextTriggerAtMillis > nowMillis },
                prefs = prefs,
            )
        }
        return triggerScheduledOrSnoozed(
            store = store,
            reminder = current,
            prefs = prefs,
            quietHours = quietHours,
            nowMillis = nowMillis,
            zoneId = zoneId,
            allowForegroundAlarm = allowForegroundAlarm,
        )
    }

    private fun triggerScheduledOrSnoozed(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
        allowForegroundAlarm: Boolean,
    ): ReconcilePlan {
        val inQuiet = quietHours.isActiveAt(nowMillis, zoneId)
        if (inQuiet && reminder.alertMode == TooDooStorageKeys.ALERT_NORMAL) {
            when (quietHours.normalAndNagBehavior) {
                TooDooStorageKeys.QUIET_NORMAL_DEFER_TO_END ->
                    return deferTriggerToQuietEnd(store, reminder, prefs, quietHours, nowMillis, zoneId)
                TooDooStorageKeys.QUIET_NORMAL_SKIP ->
                    return skipQuietOccurrence(store, reminder, prefs, quietHours, nowMillis, zoneId)
            }
        }

        val silentDelivery = isSilentDelivery(reminder.alertMode, quietHours, inQuiet)
        val alarmDowngraded =
            inQuiet &&
                reminder.alertMode == TooDooStorageKeys.ALERT_ALARM &&
                quietHours.alarmBehavior == TooDooStorageKeys.QUIET_ALARM_DOWNGRADE
        val alarmShouldRing =
            allowForegroundAlarm &&
                reminder.alertMode == TooDooStorageKeys.ALERT_ALARM &&
                !alarmDowngraded
        val initialNextNag = computeInitialNextNagAt(reminder, quietHours, inQuiet, nowMillis, zoneId)

        val rule = store.loadScheduleRule(reminder.id)
        if (reminder.kind == TooDooStorageKeys.KIND_RECURRING &&
            rule != null &&
            reminder.state != TooDooStorageKeys.STATE_SNOOZED
        ) {
            return fireInitialRecurring(
                store = store,
                reminder = reminder,
                rule = rule,
                prefs = prefs,
                silent = silentDelivery,
                alarmRinging = alarmShouldRing,
                nextNagAtMillis = initialNextNag,
                nowMillis = nowMillis,
                zoneId = zoneId,
            )
        }

        val fired = reminder.copy(
            state = TooDooStorageKeys.STATE_DUE,
            snoozedUntilMillis = null,
            missedCount = if (reminder.missedCount > 0) reminder.missedCount else 1,
            nagsSentCount = 0,
            nextNagAtMillis = initialNextNag,
            alarmRinging = alarmShouldRing,
            updatedAtMillis = nowMillis,
        )
        return commitDueOutcome(store, fired, rule = null, prefs = prefs, silent = silentDelivery, nowMillis = nowMillis)
    }

    private fun fireInitialRecurring(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        rule: NativeScheduleRuleRow,
        prefs: NativePreferences,
        silent: Boolean,
        alarmRinging: Boolean,
        nextNagAtMillis: Long?,
        nowMillis: Long,
        zoneId: ZoneId,
    ): ReconcilePlan {
        val firedSlot = reminder.scheduledAtMillis
        val missedCount: Int
        val issuedCount: Int
        val nextFutureMillis: Long?

        // Preserve pre-computed Fixed Clock slot when waking from defer_to_end without double-stepping.
        val existingNext = reminder.nextOccurrenceAtMillis
        if (existingNext != null && existingNext > nowMillis) {
            missedCount = 1
            issuedCount = rule.issuedOccurrences
            nextFutureMillis = existingNext
        } else {
            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                startSlotMillis = firedSlot,
                rule = rule,
                initialMissed = 1,
                initialIssued = rule.issuedOccurrences + 1,
                nowMillis = nowMillis,
                zoneId = zoneId,
            )
            missedCount = progression.missedCount
            issuedCount = progression.issuedCount
            nextFutureMillis = progression.nextFutureMillis
        }

        store.recordOccurrenceFired(reminder.id, firedSlot, nowMillis, missedCount)
        val updatedRule = rule.copy(issuedOccurrences = issuedCount)
        val fired = reminder.copy(
            state = TooDooStorageKeys.STATE_DUE,
            snoozedUntilMillis = null,
            missedCount = missedCount,
            scheduledAtMillis = firedSlot,
            nextOccurrenceAtMillis = nextFutureMillis,
            nagsSentCount = 0,
            nextNagAtMillis = nextNagAtMillis,
            alarmRinging = alarmRinging,
            updatedAtMillis = nowMillis,
        )
        return commitDueOutcome(store, fired, updatedRule, prefs, silent, nowMillis)
    }

    private fun reconcileAlreadyDue(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
    ): ReconcilePlan {
        val coalesced = coalesceRecurring(
            store = store,
            reminder = reminder,
            quietHours = quietHours,
            nowMillis = nowMillis,
            zoneId = zoneId,
        )
        var current = coalesced.updatedReminder
        var payloadToPost = coalesced.postPayload

        val nagMinutes = current.followUpNagMinutes
        val nextNag = current.nextNagAtMillis
        if (nagMinutes != null &&
            nextNag != null &&
            nextNag <= nowMillis &&
            current.nagsSentCount < current.followUpNagMaxCount
        ) {
            if (quietHours.isActiveAt(nowMillis, zoneId)) {
                val targetNag = if (quietHours.normalAndNagBehavior == TooDooStorageKeys.QUIET_NORMAL_SKIP) {
                    var candidate = nextNag + nagMinutes * 60_000L
                    while (candidate <= nowMillis || quietHours.isActiveAt(candidate, zoneId)) {
                        candidate += nagMinutes * 60_000L
                    }
                    candidate
                } else {
                    quietHours.nextEndAfter(nowMillis, zoneId)
                }
                current = current.copy(nextNagAtMillis = targetNag, updatedAtMillis = nowMillis)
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
                    current.copy(alertMode = TooDooStorageKeys.ALERT_NORMAL),
                    prefs,
                    silent = false,
                )
            }
        }

        val remainingOcc = current.nextOccurrenceAtMillis
        val remainingNag = current.nextNagAtMillis
        val hasNext =
            (remainingOcc != null && remainingOcc > nowMillis) ||
                (remainingNag != null && remainingNag > nowMillis)
        return ReconcilePlan(
            postPayload = payloadToPost,
            nextTriggerReminder = current.takeIf { hasNext },
            prefs = prefs,
        )
    }

    private data class CoalesceResult(
        val updatedReminder: NativeReminderRow,
        val postPayload: NotificationPayload? = null,
    )

    private fun coalesceRecurring(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
    ): CoalesceResult {
        val rule = store.loadScheduleRule(reminder.id)
        val nextSlot = reminder.nextOccurrenceAtMillis
        if (reminder.kind != TooDooStorageKeys.KIND_RECURRING ||
            rule == null ||
            rule.anchorMode != TooDooStorageKeys.ANCHOR_FIXED_CLOCK ||
            nextSlot == null ||
            nextSlot > nowMillis
        ) {
            return CoalesceResult(reminder)
        }

        val inQuiet = quietHours.isActiveAt(nowMillis, zoneId)
        if (inQuiet && reminder.alertMode == TooDooStorageKeys.ALERT_NORMAL) {
            if (quietHours.normalAndNagBehavior == TooDooStorageKeys.QUIET_NORMAL_DEFER_TO_END) {
                val wakeAt = quietHours.nextEndAfter(nowMillis, zoneId)
                val deferred = reminder.copy(nextOccurrenceAtMillis = wakeAt, updatedAtMillis = nowMillis)
                store.upsertReminder(deferred)
                return CoalesceResult(deferred)
            }
            if (quietHours.normalAndNagBehavior == TooDooStorageKeys.QUIET_NORMAL_SKIP) {
                val progression = TooDooScheduleCalculator.advancePastQuietHours(
                    startSlotMillis = nextSlot,
                    rule = rule,
                    initialIssued = rule.issuedOccurrences + 1,
                    nowMillis = nowMillis,
                    quietHours = quietHours,
                    zoneId = zoneId,
                )
                val updated = reminder.copy(
                    nextOccurrenceAtMillis = progression.nextFutureMillis,
                    updatedAtMillis = nowMillis,
                )
                store.upsertReminder(updated, rule.copy(issuedOccurrences = progression.issuedCount))
                return CoalesceResult(updated)
            }
        }

        val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
            startSlotMillis = nextSlot,
            rule = rule,
            initialMissed = reminder.missedCount + 1,
            initialIssued = rule.issuedOccurrences + 1,
            nowMillis = nowMillis,
            zoneId = zoneId,
        )
        store.findOpenOccurrence(reminder.id)?.let { open ->
            store.upsertOccurrence(open.copy(missedCount = progression.missedCount))
        }
        val alarmDowngraded =
            inQuiet &&
                reminder.alertMode == TooDooStorageKeys.ALERT_ALARM &&
                quietHours.alarmBehavior == TooDooStorageKeys.QUIET_ALARM_DOWNGRADE
        val coalesced = reminder.copy(
            missedCount = progression.missedCount,
            nextOccurrenceAtMillis = progression.nextFutureMillis,
            alarmRinging =
                reminder.alarmRinging ||
                    (reminder.state == TooDooStorageKeys.STATE_DUE &&
                        reminder.alertMode == TooDooStorageKeys.ALERT_ALARM &&
                        !alarmDowngraded),
            updatedAtMillis = nowMillis,
        )
        store.upsertReminder(coalesced, rule.copy(issuedOccurrences = progression.issuedCount))
        val payload = if (reminder.state == TooDooStorageKeys.STATE_DUE) {
            buildNotificationPayload(coalesced, store.loadPreferences(), isSilentDelivery(coalesced.alertMode, quietHours, inQuiet))
        } else {
            null
        }
        return CoalesceResult(coalesced, payload)
    }

    private fun deferTriggerToQuietEnd(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
    ): ReconcilePlan {
        val wakeAt = quietHours.nextEndAfter(nowMillis, zoneId)
        if (reminder.state == TooDooStorageKeys.STATE_SNOOZED) {
            val deferred = reminder.copy(snoozedUntilMillis = wakeAt, updatedAtMillis = nowMillis)
            store.upsertReminder(deferred)
            return ReconcilePlan(nextTriggerReminder = deferred, prefs = prefs)
        }
        val rule = store.loadScheduleRule(reminder.id)
        var alignedNext: Long? = null
        var updatedRule = rule
        if (reminder.kind == TooDooStorageKeys.KIND_RECURRING &&
            rule != null &&
            rule.anchorMode == TooDooStorageKeys.ANCHOR_FIXED_CLOCK
        ) {
            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                startSlotMillis = reminder.scheduledAtMillis,
                rule = rule,
                initialMissed = 1,
                initialIssued = rule.issuedOccurrences + 1,
                nowMillis = wakeAt,
                zoneId = zoneId,
            )
            alignedNext = progression.nextFutureMillis
            updatedRule = rule.copy(issuedOccurrences = progression.issuedCount)
        }
        val deferred = reminder.copy(
            scheduledAtMillis = wakeAt,
            nextOccurrenceAtMillis = alignedNext,
            updatedAtMillis = nowMillis,
        )
        store.upsertReminder(deferred, updatedRule)
        return ReconcilePlan(nextTriggerReminder = deferred, prefs = prefs)
    }

    private fun skipQuietOccurrence(
        store: TooDooNativeStore,
        reminder: NativeReminderRow,
        prefs: NativePreferences,
        quietHours: NativeQuietHoursConfig,
        nowMillis: Long,
        zoneId: ZoneId,
    ): ReconcilePlan {
        val rule = store.loadScheduleRule(reminder.id)
        if (reminder.kind == TooDooStorageKeys.KIND_RECURRING && rule != null) {
            val existingNext = reminder.nextOccurrenceAtMillis
            val nextAwakeMillis: Long?
            val nextIssued: Int
            if (reminder.state == TooDooStorageKeys.STATE_SNOOZED &&
                existingNext != null &&
                existingNext > nowMillis &&
                !quietHours.isActiveAt(existingNext, zoneId)
            ) {
                nextAwakeMillis = existingNext
                nextIssued = rule.issuedOccurrences
            } else {
                val initialIssued = if (reminder.state == TooDooStorageKeys.STATE_SNOOZED) {
                    rule.issuedOccurrences
                } else {
                    rule.issuedOccurrences + 1
                }
                val progression = TooDooScheduleCalculator.advancePastQuietHours(
                    startSlotMillis = existingNext ?: reminder.scheduledAtMillis,
                    rule = rule,
                    initialIssued = initialIssued,
                    nowMillis = nowMillis,
                    quietHours = quietHours,
                    zoneId = zoneId,
                )
                nextAwakeMillis = progression.nextFutureMillis
                nextIssued = progression.issuedCount
            }

            val updatedRule = rule.copy(issuedOccurrences = nextIssued)
            if (nextAwakeMillis == null) {
                store.upsertReminder(completedCopy(reminder, nowMillis), updatedRule)
                return ReconcilePlan(cancelAllForReminder = true)
            }
            val updated = reminder.copy(
                state = TooDooStorageKeys.STATE_SCHEDULED,
                scheduledAtMillis = nextAwakeMillis,
                snoozedUntilMillis = null,
                nextOccurrenceAtMillis = null,
                missedCount = 0,
                nagsSentCount = 0,
                nextNagAtMillis = null,
                alarmRinging = false,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(updated, updatedRule)
            return ReconcilePlan(nextTriggerReminder = updated, prefs = prefs)
        }

        store.upsertReminder(completedCopy(reminder, nowMillis))
        return ReconcilePlan(cancelAllForReminder = true)
    }

    private fun commitDueOutcome(
        store: TooDooNativeStore,
        fired: NativeReminderRow,
        rule: NativeScheduleRuleRow?,
        prefs: NativePreferences,
        silent: Boolean,
        nowMillis: Long,
    ): ReconcilePlan {
        store.upsertReminder(fired, rule)
        val hasFutureTrigger =
            (fired.nextOccurrenceAtMillis != null && fired.nextOccurrenceAtMillis > nowMillis) ||
                (fired.nextNagAtMillis != null && fired.nextNagAtMillis > nowMillis)
        return ReconcilePlan(
            postPayload = buildNotificationPayload(fired, prefs, silent),
            nextTriggerReminder = fired.takeIf { hasFutureTrigger },
            prefs = prefs,
        )
    }

    private fun computeInitialNextNagAt(
        reminder: NativeReminderRow,
        quietHours: NativeQuietHoursConfig,
        inQuiet: Boolean,
        nowMillis: Long,
        zoneId: ZoneId,
    ): Long? {
        val intervalMin = reminder.followUpNagMinutes ?: return null
        if (reminder.followUpNagMaxCount <= 0 ||
            reminder.nagsSentCount >= reminder.followUpNagMaxCount
        ) {
            return null
        }
        if (inQuiet && quietHours.normalAndNagBehavior != TooDooStorageKeys.QUIET_NORMAL_SKIP) {
            return quietHours.nextEndAfter(nowMillis, zoneId)
        }
        return nowMillis + intervalMin * 60_000L
    }

    private fun isSilentDelivery(
        alertMode: String,
        quietHours: NativeQuietHoursConfig,
        inQuiet: Boolean,
    ): Boolean {
        if (!inQuiet) return false
        return if (alertMode == TooDooStorageKeys.ALERT_ALARM) {
            quietHours.alarmBehavior == TooDooStorageKeys.QUIET_ALARM_DOWNGRADE
        } else {
            quietHours.normalAndNagBehavior == TooDooStorageKeys.QUIET_NORMAL_POST_SILENT_PAUSE
        }
    }

    private fun triggerRequestFromRow(
        reminder: NativeReminderRow,
        prefs: NativePreferences,
    ): TriggerRequest = TriggerRequest(
        reminderId = reminder.id,
        title = reminder.title,
        triggerAtMillis = reminder.nextTriggerAtMillis,
        alertMode = reminder.alertMode,
        sticky = reminder.sticky,
        chimeId = prefs.selectedChime,
        vibrationOnly = prefs.vibrationOnly,
        maskOnLockScreen = prefs.maskLockScreen,
    )

    fun silenceAlarmAfterTimeout(
        context: Context,
        store: TooDooNativeStore,
        reminderId: String,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
        zoneId: ZoneId = ZoneId.systemDefault(),
    ): NotificationPayload? {
        val plan = store.runInTransaction {
            val reminder = store.loadReminder(reminderId) ?: return@runInTransaction ReconcilePlan()
            if (reminder.state != TooDooStorageKeys.STATE_DUE) {
                return@runInTransaction ReconcilePlan(cancelAllForReminder = false)
            }
            val prefs = store.loadPreferences()
            val quietHours = store.loadQuietHours()
            val inQuiet = quietHours.isActiveAt(nowMillis, zoneId)
            val resolvedNextNag =
                reminder.nextNagAtMillis?.takeIf { it > nowMillis }
                    ?: computeInitialNextNagAt(reminder, quietHours, inQuiet, nowMillis, zoneId)

            val updated = reminder.copy(
                alarmRinging = false,
                nextNagAtMillis = resolvedNextNag,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(updated)

            val hasFutureTrigger =
                (updated.nextOccurrenceAtMillis != null && updated.nextOccurrenceAtMillis > nowMillis) ||
                    (updated.nextNagAtMillis != null && updated.nextNagAtMillis > nowMillis)
            val payload = if (updated.sticky) {
                buildNotificationPayload(updated, prefs, silent = true)
            } else {
                null
            }
            ReconcilePlan(
                postPayload = payload,
                nextTriggerReminder = updated.takeIf { hasFutureTrigger },
                prefs = prefs,
            )
        }
        return applyPlanPostTransaction(context, reminderId, plan, nowMillis)
    }

    fun completeFromShade(
        context: Context,
        store: TooDooNativeStore,
        reminderId: String,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
        zoneId: ZoneId = ZoneId.systemDefault(),
    ) {
        val plan = store.runInTransaction {
            val existing = store.loadReminder(reminderId)
            if (existing == null || isTerminalState(existing.state)) {
                return@runInTransaction ReconcilePlan(cancelAllForReminder = true)
            }
            val prefs = store.loadPreferences()
            val open = store.findOpenOccurrence(reminderId)
            if (open != null) {
                store.upsertOccurrence(
                    open.copy(
                        resolvedAtMillis = nowMillis,
                        resolution = "completed",
                    ),
                )
            }

            val rule = store.loadScheduleRule(reminderId)
            if (existing.kind == TooDooStorageKeys.KIND_RECURRING && rule != null) {
                var updatedRule = if (open == null) {
                    val bumped = rule.copy(issuedOccurrences = rule.issuedOccurrences + 1)
                    store.upsertOccurrence(
                        NativeOccurrenceRow(
                            id = UUID.randomUUID().toString(),
                            reminderId = existing.id,
                            scheduledForMillis = existing.scheduledAtMillis,
                            firedAtMillis = nowMillis,
                            resolvedAtMillis = nowMillis,
                            resolution = "completed",
                            missedCount = 1,
                        ),
                    )
                    bumped
                } else {
                    rule
                }

                val nextTrigger: Long? = when {
                    updatedRule.anchorMode != TooDooStorageKeys.ANCHOR_FIXED_CLOCK ->
                        TooDooScheduleCalculator.computeNextTrigger(
                            anchorMillis = nowMillis,
                            rule = updatedRule,
                            totalIssuedCount = updatedRule.issuedOccurrences,
                            zoneId = zoneId,
                        )
                    existing.state == TooDooStorageKeys.STATE_SCHEDULED ->
                        TooDooScheduleCalculator.computeNextTrigger(
                            anchorMillis = existing.scheduledAtMillis,
                            rule = updatedRule,
                            totalIssuedCount = updatedRule.issuedOccurrences,
                            zoneId = zoneId,
                        )
                    else -> {
                        val candidate = existing.nextOccurrenceAtMillis
                        if (candidate == null || candidate > nowMillis) {
                            candidate
                        } else {
                            val progression = TooDooScheduleCalculator.advanceCoalescedSlots(
                                startSlotMillis = candidate,
                                rule = updatedRule,
                                initialMissed = 0,
                                initialIssued = updatedRule.issuedOccurrences + 1,
                                nowMillis = nowMillis,
                                quietHours = null,
                                zoneId = zoneId,
                            )
                            updatedRule = updatedRule.copy(issuedOccurrences = progression.issuedCount)
                            progression.nextFutureMillis
                        }
                    }
                }

                if (nextTrigger == null) {
                    store.upsertReminder(completedCopy(existing, nowMillis), updatedRule)
                    return@runInTransaction ReconcilePlan(cancelAllForReminder = true)
                }

                val rescheduled = existing.copy(
                    state = TooDooStorageKeys.STATE_SCHEDULED,
                    scheduledAtMillis = nextTrigger,
                    snoozedUntilMillis = null,
                    nextOccurrenceAtMillis = null,
                    missedCount = 0,
                    nagsSentCount = 0,
                    nextNagAtMillis = null,
                    alarmRinging = false,
                    updatedAtMillis = nowMillis,
                )
                store.upsertReminder(rescheduled, updatedRule)
                return@runInTransaction ReconcilePlan(nextTriggerReminder = rescheduled, prefs = prefs)
            }

            store.upsertReminder(completedCopy(existing, nowMillis))
            ReconcilePlan(cancelAllForReminder = true)
        }
        applyPlanPostTransaction(context, reminderId, plan, nowMillis)
    }

    fun snoozeFromShade(
        context: Context,
        store: TooDooNativeStore,
        reminderId: String,
        durationMillis: Long,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
    ) {
        if (durationMillis <= 0L) return
        val plan = store.runInTransaction {
            val existing = store.loadReminder(reminderId)
            if (existing == null || isTerminalState(existing.state)) {
                return@runInTransaction ReconcilePlan(cancelAllForReminder = true)
            }
            val prefs = store.loadPreferences()
            val snoozed = existing.copy(
                state = TooDooStorageKeys.STATE_SNOOZED,
                snoozedUntilMillis = nowMillis + durationMillis,
                nagsSentCount = 0,
                nextNagAtMillis = null,
                alarmRinging = false,
                updatedAtMillis = nowMillis,
            )
            store.upsertReminder(snoozed)
            ReconcilePlan(nextTriggerReminder = snoozed, prefs = prefs)
        }
        applyPlanPostTransaction(context, reminderId, plan, nowMillis)
    }

    private fun isTerminalState(state: String): Boolean =
        state in setOf(
            TooDooStorageKeys.STATE_COMPLETED,
            TooDooStorageKeys.STATE_ARCHIVED,
            TooDooStorageKeys.STATE_DELETED,
        )

    private fun completedCopy(reminder: NativeReminderRow, nowMillis: Long): NativeReminderRow =
        reminder.copy(
            state = TooDooStorageKeys.STATE_COMPLETED,
            snoozedUntilMillis = null,
            nextOccurrenceAtMillis = null,
            missedCount = 0,
            nagsSentCount = 0,
            nextNagAtMillis = null,
            alarmRinging = false,
            updatedAtMillis = nowMillis,
        )

    private fun applyPlanPostTransaction(
        context: Context,
        reminderId: String,
        plan: ReconcilePlan,
        nowMillis: Long,
    ): NotificationPayload? {
        if (plan.cancelAllForReminder) {
            TooDooAlarmScheduler.cancelTrigger(context, reminderId)
            TooDooNotificationHelper.cancelNotification(context, reminderId)
            return null
        }
        plan.nextTriggerReminder?.let { row ->
            if (row.nextTriggerAtMillis > nowMillis) {
                TooDooAlarmScheduler.scheduleTrigger(context, triggerRequestFromRow(row, plan.prefs))
            }
        }
        return plan.postPayload
    }

    fun reconcileAllAfterSystemEvent(
        context: Context,
        store: TooDooNativeStore,
        action: String,
        nowMillis: Long = TooDooClockProvider.nowMillis(),
        zoneId: ZoneId = ZoneId.systemDefault(),
    ) {
        val isColdBootOrUpgrade =
            action == Intent.ACTION_BOOT_COMPLETED || action == Intent.ACTION_MY_PACKAGE_REPLACED
        val (prefs, recoverableIds) = store.runInTransaction {
            if (isColdBootOrUpgrade) {
                store.clearStaleAlarmRinging(nowMillis)
            }
            store.loadPreferences() to store.listRecoverableReminders().map { it.id }
        }

        recoverableIds.forEach { reminderId ->
            val startGen = TooDooStickyGuard.generationFor(context, reminderId)
            val posted = reconcileScheduledTrigger(
                context = context,
                store = store,
                reminderId = reminderId,
                nowMillis = nowMillis,
                zoneId = zoneId,
                // Android 12–16 blocks mediaPlayback FGS starts from BOOT_COMPLETED / system broadcasts.
                allowForegroundAlarm = false,
            )
            if (posted != null) {
                TooDooStickyGuard.postIfNotCancelled(
                    context = context,
                    expectedGeneration = startGen,
                    payload = posted,
                    allowForegroundAlarm = false,
                )
            } else if (isColdBootOrUpgrade) {
                val latest = store.loadReminder(reminderId)
                if (latest != null && latest.state == TooDooStorageKeys.STATE_DUE && latest.sticky) {
                    TooDooStickyGuard.postIfNotCancelled(
                        context = context,
                        expectedGeneration = startGen,
                        payload = buildNotificationPayload(latest, prefs, silent = true),
                        allowForegroundAlarm = false,
                    )
                }
            }
        }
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
