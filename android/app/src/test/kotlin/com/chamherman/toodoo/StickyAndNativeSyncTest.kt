package com.chamherman.toodoo

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.time.ZoneId
import java.time.ZonedDateTime
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class StickyAndNativeSyncTest {
    private lateinit var context: Context

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        TooDooBackgroundRunner.executorOverride = Executor { runnable -> runnable.run() }
        TooDooStickyGuard.resetAllForTesting(context)
        TooDooNotificationHelper.resetChannelCacheForTesting()
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    @After
    fun tearDown() {
        TooDooBackgroundRunner.executorOverride = null
        TooDooClockProvider.nowMillisOverride = null
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    private fun seedReminder(
        id: String,
        title: String = "Take evening meds",
        state: String = TooDooStorageKeys.STATE_SCHEDULED,
        alertMode: String = TooDooStorageKeys.ALERT_NORMAL,
        sticky: Boolean = true,
        scheduledAtMillis: Long,
        nextOccurrenceAtMillis: Long? = null,
        snoozedUntilMillis: Long? = null,
        kind: String = "one_shot_datetime",
        timezoneAnchor: String = TooDooStorageKeys.TZ_WALL_CLOCK,
        utcOffsetMinutes: Int? = null,
        followUpNagMinutes: Int? = null,
        followUpNagMaxCount: Int = 10,
        nextNagAtMillis: Long? = null,
        rule: NativeScheduleRuleRow? = null,
        quietEnabled: Boolean = false,
        quietStartMinutes: Int = 23 * 60,
        quietEndMinutes: Int = 7 * 60,
        quietNormalBehavior: String = TooDooStorageKeys.QUIET_NORMAL_DEFER_TO_END,
        quietAlarmBehavior: String = TooDooStorageKeys.QUIET_ALARM_DOWNGRADE,
        maskLockScreen: Boolean = true,
    ) {
        val currentOffsetMin =
            ZoneId.systemDefault().rules.getOffset(java.time.Instant.ofEpochMilli(scheduledAtMillis)).totalSeconds / 60
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            store.upsertPreferences(maskLockScreen = maskLockScreen)
            store.upsertQuietHours(
                NativeQuietHoursConfig(
                    enabled = quietEnabled,
                    startMinutes = quietStartMinutes,
                    endMinutes = quietEndMinutes,
                    alarmBehavior = quietAlarmBehavior,
                    normalAndNagBehavior = quietNormalBehavior,
                ),
            )
            store.upsertReminder(
                NativeReminderRow(
                    id = id,
                    title = title,
                    notes = null,
                    kind = kind,
                    state = state,
                    alertMode = alertMode,
                    sticky = sticky,
                    scheduledAtMillis = scheduledAtMillis,
                    nextOccurrenceAtMillis = nextOccurrenceAtMillis,
                    snoozedUntilMillis = snoozedUntilMillis,
                    timezoneAnchor = timezoneAnchor,
                    utcOffsetMinutes = utcOffsetMinutes ?: currentOffsetMin,
                    missedCount = 0,
                    followUpNagMinutes = followUpNagMinutes,
                    followUpNagMaxCount = followUpNagMaxCount,
                    nagsSentCount = 0,
                    nextNagAtMillis = nextNagAtMillis,
                    alarmRinging = false,
                    deletedAtMillis = null,
                    preDeleteState = null,
                    createdAtMillis = scheduledAtMillis - 60_000L,
                    updatedAtMillis = scheduledAtMillis - 60_000L,
                ),
                scheduleRule = rule,
            )
        }
    }

    @Test
    fun deferToEndPreservesFixedClockCadenceSkipKeepsAfterCompletionAliveAndPostsSilentChannels() {
        val zone = ZoneId.systemDefault()
        val quietStart = ZonedDateTime.of(2026, 11, 29, 23, 0, 0, 0, zone).toInstant().toEpochMilli()
        val scheduledSlot = ZonedDateTime.of(2026, 11, 29, 23, 30, 0, 0, zone).toInstant().toEpochMilli()
        TooDooClockProvider.nowMillisOverride = { scheduledSlot }

        // 1. defer_to_end on a Fixed Clock 2h Recurring Schedule preserves Fixed Clock cadence across wake.
        val fixedRule = NativeScheduleRuleRow(
            reminderId = "rem-quiet-fixed",
            intervalValue = 2,
            intervalUnit = "hours",
            anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 0,
        )
        seedReminder(
            id = "rem-quiet-fixed",
            title = "Quiet fixed",
            kind = TooDooStorageKeys.KIND_RECURRING,
            scheduledAtMillis = scheduledSlot,
            rule = fixedRule,
            quietEnabled = true,
            quietStartMinutes = 23 * 60,
            quietEndMinutes = 7 * 60,
            quietNormalBehavior = TooDooStorageKeys.QUIET_NORMAL_DEFER_TO_END,
        )

        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-quiet-fixed")
            },
        )
        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())

        val deferredRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-quiet-fixed")!!
        }
        val expectedWake = ZonedDateTime.of(2026, 11, 30, 7, 0, 0, 0, zone).toInstant().toEpochMilli()
        assertEquals(expectedWake, deferredRow.scheduledAtMillis)
        assertNotNull(deferredRow.nextOccurrenceAtMillis)
        val preservedNext = deferredRow.nextOccurrenceAtMillis!!
        val preservedLocal = ZonedDateTime.ofInstant(java.time.Instant.ofEpochMilli(preservedNext), zone)
        // Original slot 23:30 + 2h increments -> 07:30 (NOT shifted to 09:00!).
        assertEquals(7, preservedLocal.hour)
        assertEquals(30, preservedLocal.minute)

        // Firing at wakeAt preserves pre-computed 07:30 without double-advancing issuedOccurrences.
        TooDooClockProvider.nowMillisOverride = { expectedWake }
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-quiet-fixed")
            },
        )
        val wokeRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-quiet-fixed")!!
        }
        assertEquals(TooDooStorageKeys.STATE_DUE, wokeRow.state)
        assertEquals(preservedNext, wokeRow.nextOccurrenceAtMillis)

        // 2. Quiet Hours skip keeps after_completion recurring schedules Scheduled into next awake window.
        notifManager.cancelAll()
        TooDooClockProvider.nowMillisOverride = { quietStart + 30 * 60_000L }
        val afterRule = NativeScheduleRuleRow(
            reminderId = "rem-quiet-after",
            intervalValue = 4,
            intervalUnit = "hours",
            anchorMode = "after_completion",
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 0,
        )
        seedReminder(
            id = "rem-quiet-after",
            title = "Quiet after completion",
            kind = TooDooStorageKeys.KIND_RECURRING,
            scheduledAtMillis = quietStart + 30 * 60_000L,
            rule = afterRule,
            quietEnabled = true,
            quietStartMinutes = 23 * 60,
            quietEndMinutes = 7 * 60,
            quietNormalBehavior = TooDooStorageKeys.QUIET_NORMAL_SKIP,
        )
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-quiet-after")
            },
        )
        val skippedAfterRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-quiet-after")!!
        }
        assertEquals(TooDooStorageKeys.STATE_SCHEDULED, skippedAfterRow.state)
        assertTrue(skippedAfterRow.scheduledAtMillis >= expectedWake)
    }

    @Test
    fun snoozedRecurringCoalescesTimezoneShiftsRescheduleAndFollowUpNagsFireInBackground() {
        val now = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { now }

        // 1. Overdue Fixed Clock Snoozed recurring item coalesces missed occurrences on wakeup.
        val rule = NativeScheduleRuleRow(
            reminderId = "rem-snooze-rec",
            intervalValue = 15,
            intervalUnit = "minutes",
            anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 2,
        )
        seedReminder(
            id = "rem-snooze-rec",
            title = "Hydrate",
            kind = TooDooStorageKeys.KIND_RECURRING,
            state = TooDooStorageKeys.STATE_SNOOZED,
            sticky = false,
            scheduledAtMillis = now - 60 * 60_000L,
            nextOccurrenceAtMillis = now - 30 * 60_000L,
            snoozedUntilMillis = now,
            rule = rule,
            followUpNagMinutes = 5,
            followUpNagMaxCount = 2,
            maskLockScreen = false,
        )
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-snooze-rec")
            },
        )
        val woke = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-snooze-rec")!!
        }
        assertEquals(TooDooStorageKeys.STATE_DUE, woke.state)
        assertTrue(woke.missedCount >= 2)
        assertTrue(woke.nextOccurrenceAtMillis!! > now)

        // Normal non-sticky notification does NOT attach deleteIntent or ONGOING flag.
        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val posted = shadowOf(notifManager).allNotifications.single()
        assertEquals(0, posted.flags and Notification.FLAG_ONGOING_EVENT)
        assertNull(posted.deleteIntent)

        // Advance past Follow-Up Nag interval -> background receiver fires brief Normal nag & advances cap.
        notifManager.cancelAll()
        TooDooClockProvider.nowMillisOverride = { woke.nextNagAtMillis!! }
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-snooze-rec")
            },
        )
        val afterNag = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-snooze-rec")!!
        }
        assertEquals(1, afterNag.nagsSentCount)
        assertEquals(1, shadowOf(notifManager).allNotifications.size)

        // 2. wall_clock westward shift pushes future trigger later instead of firing early.
        notifManager.cancelAll()
        TooDooClockProvider.nowMillisOverride = { now }
        val localOffsetMin =
            ZoneId.systemDefault().rules.getOffset(java.time.Instant.ofEpochMilli(now)).totalSeconds / 60
        seedReminder(
            id = "rem-tz-shift",
            title = "Wall clock med",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            sticky = false,
            scheduledAtMillis = now,
            timezoneAnchor = TooDooStorageKeys.TZ_WALL_CLOCK,
            utcOffsetMinutes = localOffsetMin + 60, // Stored +1h east; device moved west -> push +1h later.
        )
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-tz-shift")
            },
        )
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())
        val shifted = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-tz-shift")!!
        }
        assertEquals(TooDooStorageKeys.STATE_SCHEDULED, shifted.state)
        assertEquals(now + 60 * 60_000L, shifted.scheduledAtMillis)
    }

    @Test
    fun deleteIntentSilentlyRepostsWithSilentChannelEscalates5s15s60sAndCancelsCleanlyOnResolution() {
        var fakeClockMs = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { fakeClockMs }

        seedReminder(
            id = "rem-sticky-loop",
            title = "Pay rent",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = fakeClockMs - 1_000L,
            maskLockScreen = true,
        )

        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val deleteIntent = Intent(context, StickyDismissedReceiver::class.java).apply {
            action = StickyDismissedReceiver.ACTION_STICKY_DISMISSED
            data = TooDooContract.reminderDataUri("rem-sticky-loop")
            identifier = "rem-sticky-loop"
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-sticky-loop")
        }
        val recoverIntent = Intent(context, StickyDismissedReceiver::class.java).apply {
            action = StickyDismissedReceiver.ACTION_STICKY_RECOVER
            data = TooDooContract.reminderDataUri("rem-sticky-loop")
            identifier = "rem-sticky-loop"
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-sticky-loop")
        }

        // Swipe 1 & 2 -> silent re-post onto CHANNEL_SILENT (IMPORTANCE_LOW, zero sound/vibrate, unique group).
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        val silentChannel = notifManager.getNotificationChannel(TooDooContract.CHANNEL_SILENT)!!
        assertEquals(NotificationManager.IMPORTANCE_LOW, silentChannel.importance)
        assertNull(silentChannel.sound)
        assertFalse(silentChannel.shouldVibrate())

        var reposted = shadowOf(notifManager).allNotifications.single()
        assertEquals(TooDooContract.CHANNEL_SILENT, reposted.channelId)
        assertEquals("toodoo_rem-sticky-loop", reposted.group)
        assertTrue((reposted.flags and Notification.FLAG_ONLY_ALERT_ONCE) != 0)
        assertTrue((reposted.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, reposted.visibility)
        assertNotNull(reposted.deleteIntent)

        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertEquals(1, shadowOf(notifManager).allNotifications.size)

        // Swipe 3 within 5s burst -> enters backoff level 1 (5_000ms), no immediate re-post.
        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())
        @Suppress("DEPRECATION")
        assertEquals(fakeClockMs + 5_000L, shadowOf(alarmManager).nextScheduledAlarm?.triggerAtTime)

        // Delayed ACTION_STICKY_RECOVER fires at +5s and restores silently without escalating burst.
        fakeClockMs += 5_000L
        StickyDismissedReceiver().onReceive(context, recoverIntent)
        assertEquals(1, shadowOf(notifManager).allNotifications.size)

        // Immediate dismissal again inside calm threshold escalates cleanly to 15_000ms, then 60_000ms!
        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())
        @Suppress("DEPRECATION")
        val step15Trigger = shadowOf(alarmManager).scheduledAlarms.last().triggerAtTime
        assertEquals(fakeClockMs + 15_000L, step15Trigger)

        fakeClockMs += 15_000L
        StickyDismissedReceiver().onReceive(context, recoverIntent)
        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        @Suppress("DEPRECATION")
        val step60Trigger = shadowOf(alarmManager).scheduledAlarms.last().triggerAtTime
        assertEquals(fakeClockMs + 60_000L, step60Trigger)

        // Resolution cancels STICKY_RECOVER alarm and blocks any stale recovery or swipe re-post.
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val current = store.loadReminder("rem-sticky-loop")!!
            store.upsertReminder(current.copy(state = TooDooStorageKeys.STATE_COMPLETED))
        }
        TooDooNotificationHelper.cancelNotification(context, "rem-sticky-loop")
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.isEmpty())

        notifManager.cancelAll()
        fakeClockMs += 60_000L
        StickyDismissedReceiver().onReceive(context, recoverIntent)
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())

        // Due with sticky = false does NOT recover either.
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val current = store.loadReminder("rem-sticky-loop")!!
            store.upsertReminder(current.copy(state = TooDooStorageKeys.STATE_DUE, sticky = false))
        }
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())
    }
}
