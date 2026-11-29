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
        TooDooStickyGuard.nowMillisOverride = null
        TooDooClockProvider.nowMillisOverride = null
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    private fun seedReminder(
        id: String,
        title: String = "Take evening meds",
        state: String = "scheduled",
        alertMode: String = "normal",
        sticky: Boolean = true,
        scheduledAtMillis: Long,
        kind: String = "one_shot_datetime",
        quietEnabled: Boolean = false,
        quietStartMinutes: Int = 23 * 60,
        quietEndMinutes: Int = 7 * 60,
        quietNormalBehavior: String = "defer_to_end",
        quietAlarmBehavior: String = "downgrade_to_silent",
        maskLockScreen: Boolean = true,
    ) {
        val db = TooDooNativeStore.openOrCreateForTesting(context)
        db.use { store ->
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
                    nextOccurrenceAtMillis = null,
                    snoozedUntilMillis = null,
                    timezoneAnchor = "wall_clock",
                    utcOffsetMinutes = 480,
                    missedCount = 0,
                    followUpNagMinutes = null,
                    followUpNagMaxCount = 10,
                    nagsSentCount = 0,
                    nextNagAtMillis = null,
                    alarmRinging = false,
                    deletedAtMillis = null,
                    preDeleteState = null,
                    createdAtMillis = scheduledAtMillis - 60_000L,
                    updatedAtMillis = scheduledAtMillis - 60_000L,
                ),
            )
        }
    }

    @Test
    fun backgroundAlarmTriggerReconcilesSqliteRespectsQuietHoursAndAttachesDeleteIntent() {
        val now = ZonedDateTime.of(2026, 11, 29, 23, 30, 0, 0, ZonedDateTime.now().zone)
            .toInstant()
            .toEpochMilli()
        TooDooClockProvider.nowMillisOverride = { now }

        // Quiet Hours enabled (23:00-07:00), defer_to_end -> Normal reminder defers without posting.
        seedReminder(
            id = "rem-quiet-defer",
            title = "Quiet deferred",
            state = "scheduled",
            alertMode = "normal",
            sticky = true,
            scheduledAtMillis = now,
            quietEnabled = true,
            quietStartMinutes = 23 * 60,
            quietEndMinutes = 7 * 60,
            quietNormalBehavior = "defer_to_end",
        )

        val triggerIntent = Intent(context, AlarmTriggerReceiver::class.java).apply {
            action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
            data = TooDooContract.reminderDataUri("rem-quiet-defer")
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-quiet-defer")
        }
        AlarmTriggerReceiver().onReceive(context, triggerIntent)

        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())
        val deferredRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-quiet-defer")!!
        }
        assertEquals("scheduled", deferredRow.state)
        assertTrue(deferredRow.scheduledAtMillis > now)

        // Resolved Archived reminder does NOT post when stale trigger arrives.
        seedReminder(
            id = "rem-archived",
            title = "Already archived",
            state = "archived",
            alertMode = "normal",
            sticky = true,
            scheduledAtMillis = now,
        )
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-archived")
            },
        )
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())

        // Ready Sticky reminder outside Quiet Hours transitions SQLite to Due and posts ongoing notification + deleteIntent.
        seedReminder(
            id = "rem-sticky-fire",
            title = "Lock medications",
            state = "scheduled",
            alertMode = "normal",
            sticky = true,
            scheduledAtMillis = now,
            quietEnabled = false,
            maskLockScreen = true,
        )
        AlarmTriggerReceiver().onReceive(
            context,
            Intent(context, AlarmTriggerReceiver::class.java).apply {
                action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
                putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-sticky-fire")
            },
        )

        val dueRow = TooDooNativeStore.openOrCreateForTesting(context).use {
            it.loadReminder("rem-sticky-fire")!!
        }
        assertEquals("due", dueRow.state)
        val posted = shadowOf(notifManager).allNotifications.single()
        assertTrue((posted.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertNotNull(posted.deleteIntent)
        val deleteBroadcast = shadowOf(posted.deleteIntent).savedIntent
        assertEquals(StickyDismissedReceiver.ACTION_STICKY_DISMISSED, deleteBroadcast.action)
        assertEquals("rem-sticky-fire", deleteBroadcast.getStringExtra(TooDooContract.EXTRA_REMINDER_ID))
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, posted.visibility)
        assertEquals(
            "1 Reminder Due",
            posted.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )
    }

    @Test
    fun deleteIntentSilentlyRepostsOnlyWhenDueAndStickyThrottlesLoopsAndStopsOnResolution() {
        var fakeClockMs = 1_800_000_000_000L
        TooDooStickyGuard.nowMillisOverride = { fakeClockMs }
        TooDooClockProvider.nowMillisOverride = { fakeClockMs }

        seedReminder(
            id = "rem-sticky-1",
            title = "Pay rent",
            state = "due",
            alertMode = "normal",
            sticky = true,
            scheduledAtMillis = fakeClockMs - 1_000L,
            maskLockScreen = true,
        )

        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val deleteIntent = Intent(context, StickyDismissedReceiver::class.java).apply {
            action = StickyDismissedReceiver.ACTION_STICKY_DISMISSED
            data = TooDooContract.reminderDataUri("rem-sticky-1")
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-sticky-1")
        }

        // First manual swipe -> silently re-posted immediately with lock-screen privacy intact.
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        var notifications = shadowOf(notifManager).allNotifications
        assertEquals(1, notifications.size)
        val reposted = notifications.single()
        assertTrue((reposted.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertNotNull(reposted.deleteIntent)
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, reposted.visibility)
        // Silent notifications include no audible sound or vibration flags (EXTRA_SILENT = true -> Notification.FLAG_ONLY_ALERT_ONCE or silent channel/builder).
        assertNull(reposted.sound)

        // Simulate rapid OS dismissal loop within 1 second (2nd allowed or 3rd+ throttled).
        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertEquals(1, shadowOf(notifManager).allNotifications.size)

        // 3rd dismissal inside 5s burst window triggers anti-loop backoff and does NOT spin immediately.
        notifManager.cancelAll()
        fakeClockMs += 200L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertTrue(shadowOf(notifManager).allNotifications.isEmpty())

        // Anti-loop backoff schedules a quiet delayed re-post via AlarmManager instead of spinning.
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.isNotEmpty())

        // Once backoff window passes, sticky dismissal recovers silently again.
        fakeClockMs += 60_000L
        StickyDismissedReceiver().onReceive(context, deleteIntent)
        assertEquals(1, shadowOf(notifManager).allNotifications.size)

        // Intentional resolution across each terminal/deferred state prevents any subsequent re-post.
        for (resolvedState in listOf("completed", "snoozed", "archived", "deleted")) {
            notifManager.cancelAll()
            fakeClockMs += 70_000L
            TooDooNativeStore.openOrCreateForTesting(context).use { store ->
                val current = store.loadReminder("rem-sticky-1")!!
                store.upsertReminder(current.copy(state = resolvedState))
            }
            StickyDismissedReceiver().onReceive(context, deleteIntent)
            assertTrue(
                "Expected no re-post after transitioning to $resolvedState",
                shadowOf(notifManager).allNotifications.isEmpty(),
            )
        }
    }
}
