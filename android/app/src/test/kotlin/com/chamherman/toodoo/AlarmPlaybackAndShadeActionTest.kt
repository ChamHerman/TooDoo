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
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.time.ZoneId
import java.util.concurrent.Executor

private class FakeAlarmAudioDriver : AlarmAudioDriver {
    var startCalls = 0
    var stopCalls = 0
    var lastChimeId: String? = null
    var lastVibrationOnly: Boolean? = null
    var active = false

    override fun start(context: Context, chimeId: String, vibrationOnly: Boolean) {
        startCalls += 1
        lastChimeId = chimeId
        lastVibrationOnly = vibrationOnly
        active = true
    }

    override fun stop() {
        stopCalls += 1
        active = false
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmPlaybackAndShadeActionTest {
    private lateinit var context: Context
    private lateinit var fakeAudio: FakeAlarmAudioDriver

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        fakeAudio = FakeAlarmAudioDriver()
        TooDooBackgroundRunner.executorOverride = Executor { runnable -> runnable.run() }
        TooDooAlarmPlaybackService.audioDriverFactory = { fakeAudio }
        TooDooStickyGuard.resetAllForTesting(context)
        TooDooNotificationHelper.resetChannelCacheForTesting()
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    @After
    fun tearDown() {
        TooDooBackgroundRunner.executorOverride = null
        TooDooAlarmPlaybackService.audioDriverFactory = { TooDooChimeAudioDriver() }
        TooDooAlarmPlaybackService.autoScheduleTimeout = true
        TooDooClockProvider.nowMillisOverride = null
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    private fun seedReminder(
        id: String,
        title: String,
        state: String = TooDooStorageKeys.STATE_DUE,
        alertMode: String = TooDooStorageKeys.ALERT_ALARM,
        sticky: Boolean = true,
        kind: String = "one_shot_datetime",
        scheduledAtMillis: Long,
        followUpNagMinutes: Int? = null,
        alarmRinging: Boolean = true,
        rule: NativeScheduleRuleRow? = null,
        quietEnabled: Boolean = false,
        maskLockScreen: Boolean = false,
    ) {
        val offsetMin =
            ZoneId.systemDefault().rules.getOffset(java.time.Instant.ofEpochMilli(scheduledAtMillis)).totalSeconds / 60
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            store.upsertPreferences(
                selectedChime = "phosphor_bell",
                vibrationOnly = false,
                maskLockScreen = maskLockScreen,
            )
            store.upsertQuietHours(
                NativeQuietHoursConfig(
                    enabled = quietEnabled,
                    startMinutes = 22 * 60,
                    endMinutes = 7 * 60,
                    alarmBehavior = TooDooStorageKeys.QUIET_ALARM_DOWNGRADE,
                    normalAndNagBehavior = TooDooStorageKeys.QUIET_NORMAL_POST_SILENT_PAUSE,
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
                    nextOccurrenceAtMillis = null,
                    snoozedUntilMillis = null,
                    timezoneAnchor = TooDooStorageKeys.TZ_WALL_CLOCK,
                    utcOffsetMinutes = offsetMin,
                    missedCount = if (state == TooDooStorageKeys.STATE_DUE) 1 else 0,
                    followUpNagMinutes = followUpNagMinutes,
                    followUpNagMaxCount = 5,
                    nagsSentCount = 0,
                    nextNagAtMillis = null,
                    alarmRinging = alarmRinging,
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
    fun alarmServiceStartsAudioWithFourActionsAndAutoSilencesAt60sToStickyAndFollowUpNag() {
        val now = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { now }
        TooDooAlarmPlaybackService.autoScheduleTimeout = false

        seedReminder(
            id = "rem-alarm-60s",
            title = "Medication Alarm",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = now,
            followUpNagMinutes = 5,
            alarmRinging = true,
            maskLockScreen = true,
        )

        val payload = NotificationPayload(
            reminderId = "rem-alarm-60s",
            title = "Medication Alarm",
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            missedCount = 1,
            silent = false,
            maskOnLockScreen = true,
            lockScreenTitle = "1 Reminder Due",
            chimeId = "phosphor_bell",
            vibrationOnly = false,
        )
        val controller = Robolectric.buildService(
            TooDooAlarmPlaybackService::class.java,
            TooDooAlarmPlaybackService.buildStartIntent(context, payload),
        ).create()
        val service = controller.get()
        controller.startCommand(0, 1)

        assertTrue(fakeAudio.active)
        assertEquals("phosphor_bell", fakeAudio.lastChimeId)

        val fgsNotif = shadowOf(service).lastForegroundNotification
        assertNotNull(fgsNotif)
        val actionTitles = fgsNotif!!.actions.map { it.title.toString() }
        assertEquals(listOf("Stop", "Done", "+15m", "+1h"), actionTitles)
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, fgsNotif.visibility)
        assertEquals(
            "1 Reminder Due",
            fgsNotif.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )

        // Trigger the 60-second auto-silence timeout cleanly.
        service.handleSixtySecondTimeoutForTesting()

        assertFalse(fakeAudio.active)
        assertTrue(shadowOf(service).isForegroundStopped)
        val silencedRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-alarm-60s")!!
        }
        assertEquals(TooDooStorageKeys.STATE_DUE, silencedRow.state)
        assertFalse(silencedRow.alarmRinging)
        assertEquals(now + 5 * 60_000L, silencedRow.nextNagAtMillis)

        // Silent Sticky notification remains posted (with Done, +15m, +1h and NO Stop) + nag armed.
        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val remainingNotif = shadowOf(notifManager).allNotifications.single()
        assertEquals(TooDooContract.CHANNEL_SILENT, remainingNotif.channelId)
        assertTrue((remainingNotif.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertEquals(listOf("Done", "+15m", "+1h"), remainingNotif.actions.map { it.title.toString() })

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.any { it.triggerAtTime == now + 5 * 60_000L })
    }

    @Test
    fun shadeActionsDoneSnooze15mSnooze1hAndStopMutateSqliteRecalculateRecurringAndClearAudio() {
        val now = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { now }

        // 1. ACTION_DONE on Recurring Schedule completes Occurrence, advances Fixed Clock trigger, and clears alert.
        val recurringRule = NativeScheduleRuleRow(
            reminderId = "rem-rec-shade",
            intervalValue = 30,
            intervalUnit = "minutes",
            anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
            activeHoursStart = null,
            activeHoursEnd = null,
            weekdaysMask = null,
            endAtMillis = null,
            maxOccurrences = null,
            issuedOccurrences = 1,
        )
        seedReminder(
            id = "rem-rec-shade",
            title = "Stand up",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            kind = TooDooStorageKeys.KIND_RECURRING,
            scheduledAtMillis = now,
            rule = recurringRule,
        )
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            store.recordOccurrenceFired("rem-rec-shade", now, now, missedCount = 1)
            val updated = store.loadReminder("rem-rec-shade")!!.copy(
                nextOccurrenceAtMillis = now + 30 * 60_000L,
            )
            store.upsertReminder(updated)
        }

        NotificationActionReceiver().onReceive(
            context,
            TooDooNotificationHelper.buildShadeActionIntent(
                context,
                NotificationActionReceiver.ACTION_DONE,
                "rem-rec-shade",
            ),
        )

        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val afterDone = store.loadReminder("rem-rec-shade")!!
            assertEquals(TooDooStorageKeys.STATE_SCHEDULED, afterDone.state)
            assertFalse(afterDone.alarmRinging)
            assertEquals(now + 30 * 60_000L, afterDone.scheduledAtMillis)
            val occurrences = store.listOccurrences("rem-rec-shade")
            assertEquals(1, occurrences.size)
            assertEquals("completed", occurrences.single().resolution)
            assertEquals(now, occurrences.single().resolvedAtMillis)
        }
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.any { it.triggerAtTime == now + 30 * 60_000L })

        // 2. ACTION_SNOOZE_15M sets snoozed +15m and schedules trigger.
        seedReminder(
            id = "rem-snooze-shade",
            title = "Call bank",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = now,
        )
        NotificationActionReceiver().onReceive(
            context,
            TooDooNotificationHelper.buildShadeActionIntent(
                context,
                NotificationActionReceiver.ACTION_SNOOZE_15M,
                "rem-snooze-shade",
            ),
        )
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val snoozed15 = store.loadReminder("rem-snooze-shade")!!
            assertEquals(TooDooStorageKeys.STATE_SNOOZED, snoozed15.state)
            assertEquals(now + 15 * 60_000L, snoozed15.snoozedUntilMillis)
            assertFalse(snoozed15.alarmRinging)
        }

        // 3. ACTION_SNOOZE_1H updates snooze +60m cleanly.
        NotificationActionReceiver().onReceive(
            context,
            TooDooNotificationHelper.buildShadeActionIntent(
                context,
                NotificationActionReceiver.ACTION_SNOOZE_1H,
                "rem-snooze-shade",
            ),
        )
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val snoozed60 = store.loadReminder("rem-snooze-shade")!!
            assertEquals(TooDooStorageKeys.STATE_SNOOZED, snoozed60.state)
            assertEquals(now + 60 * 60_000L, snoozed60.snoozedUntilMillis)
        }

        // 4. ACTION_STOP_ALARM silences ringing Alarm while preserving Sticky Due notification & Follow-Up Nag.
        seedReminder(
            id = "rem-stop-shade",
            title = "Water kettle",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = now,
            followUpNagMinutes = 10,
            alarmRinging = true,
        )
        NotificationActionReceiver().onReceive(
            context,
            TooDooNotificationHelper.buildShadeActionIntent(
                context,
                NotificationActionReceiver.ACTION_STOP_ALARM,
                "rem-stop-shade",
            ),
        )
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val stopped = store.loadReminder("rem-stop-shade")!!
            assertEquals(TooDooStorageKeys.STATE_DUE, stopped.state)
            assertFalse(stopped.alarmRinging)
            assertEquals(now + 10 * 60_000L, stopped.nextNagAtMillis)
        }
        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val stickyLeft = shadowOf(notifManager).allNotifications.single()
        assertEquals(TooDooContract.CHANNEL_SILENT, stickyLeft.channelId)
        assertTrue((stickyLeft.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertEquals(listOf("Done", "+15m", "+1h"), stickyLeft.actions.map { it.title.toString() })
    }
}
