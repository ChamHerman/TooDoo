package com.chamherman.toodoo

import android.app.AlarmManager
import android.app.Application
import android.app.Notification
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.provider.Settings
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
import org.robolectric.shadows.ShadowAlarmManager
import org.robolectric.shadows.ShadowBuild
import java.time.Instant
import java.time.ZoneId
import java.util.TimeZone
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class SystemRecoveryAndOemHealthTest {
    private lateinit var context: Context
    private lateinit var defaultTimeZone: TimeZone

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        defaultTimeZone = TimeZone.getDefault()
        TooDooBackgroundRunner.executorOverride = Executor { runnable -> runnable.run() }
        TooDooStickyGuard.resetAllForTesting(context)
        TooDooNotificationHelper.resetChannelCacheForTesting()
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    @After
    fun tearDown() {
        TimeZone.setDefault(defaultTimeZone)
        TooDooBackgroundRunner.executorOverride = null
        TooDooClockProvider.nowMillisOverride = null
        TooDooNativeSyncBus.setDatabaseListener(null)
        TooDooNativeSyncBus.setHealthCheckListener(null)
        ShadowBuild.reset()
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    private fun seed(
        id: String,
        title: String,
        state: String,
        alertMode: String = TooDooStorageKeys.ALERT_NORMAL,
        sticky: Boolean = false,
        scheduledAtMillis: Long,
        snoozedUntilMillis: Long? = null,
        timezoneAnchor: String = TooDooStorageKeys.TZ_WALL_CLOCK,
        utcOffsetMinutes: Int = 0,
        followUpNagMinutes: Int? = null,
        nextNagAtMillis: Long? = null,
        alarmRinging: Boolean = false,
        maskLockScreen: Boolean? = null,
    ) {
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            if (maskLockScreen != null) {
                store.upsertPreferences(
                    selectedChime = "classic_beep",
                    vibrationOnly = false,
                    maskLockScreen = maskLockScreen,
                )
            }
            store.upsertReminder(
                NativeReminderRow(
                    id = id,
                    title = title,
                    notes = null,
                    kind = "one_shot_datetime",
                    state = state,
                    alertMode = alertMode,
                    sticky = sticky,
                    scheduledAtMillis = scheduledAtMillis,
                    nextOccurrenceAtMillis = null,
                    snoozedUntilMillis = snoozedUntilMillis,
                    timezoneAnchor = timezoneAnchor,
                    utcOffsetMinutes = utcOffsetMinutes,
                    missedCount = if (state == TooDooStorageKeys.STATE_DUE) 1 else 0,
                    followUpNagMinutes = followUpNagMinutes,
                    followUpNagMaxCount = 5,
                    nagsSentCount = 0,
                    nextNagAtMillis = nextNagAtMillis,
                    alarmRinging = alarmRinging,
                    deletedAtMillis = null,
                    preDeleteState = null,
                    createdAtMillis = scheduledAtMillis - 60_000L,
                    updatedAtMillis = scheduledAtMillis - 60_000L,
                ),
            )
        }
    }

    @Test
    fun bootCompletedAndPackageReplacedRestoreTriggersSilentlyRestoreStickyAndClearStaleRinging() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val now = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { now }

        var dbNotifications = 0
        TooDooNativeSyncBus.setDatabaseListener { dbNotifications += 1 }

        seed(
            id = "rem-boot-sched",
            title = "Scheduled after boot",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            scheduledAtMillis = now + 2 * 3_600_000L,
        )
        seed(
            id = "rem-boot-snooze",
            title = "Snoozed after boot",
            state = TooDooStorageKeys.STATE_SNOOZED,
            scheduledAtMillis = now - 30 * 60_000L,
            snoozedUntilMillis = now + 15 * 60_000L,
        )
        seed(
            id = "rem-boot-due-sticky",
            title = "Unfinished sticky alarm",
            state = TooDooStorageKeys.STATE_DUE,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = now - 60_000L,
            followUpNagMinutes = 10,
            nextNagAtMillis = now + 10 * 60_000L,
            alarmRinging = true,
            maskLockScreen = true,
        )
        seed(
            id = "rem-boot-done",
            title = "Already finished",
            state = TooDooStorageKeys.STATE_COMPLETED,
            sticky = true,
            scheduledAtMillis = now - 60_000L,
        )

        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_BOOT_COMPLETED))

        val app = context.applicationContext as Application
        assertNull(shadowOf(app).nextStartedActivity)
        assertTrue(dbNotifications >= 1)

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        val triggerTimes = shadowOf(alarmManager).scheduledAlarms.map { it.triggerAtTime }.toSet()
        assertTrue(triggerTimes.contains(now + 2 * 3_600_000L))
        assertTrue(triggerTimes.contains(now + 15 * 60_000L))
        assertTrue(triggerTimes.contains(now + 10 * 60_000L))

        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val restored = shadowOf(notifManager).allNotifications.single()
        assertEquals(TooDooContract.CHANNEL_SILENT, restored.channelId)
        assertTrue((restored.flags and Notification.FLAG_ONGOING_EVENT) != 0)
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, restored.visibility)
        assertEquals(
            "1 Reminder Due",
            restored.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )

        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            assertFalse(store.loadReminder("rem-boot-due-sticky")!!.alarmRinging)
        }

        // MY_PACKAGE_REPLACED performs full recovery again without launching UI.
        notifManager.cancelAll()
        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_MY_PACKAGE_REPLACED))
        assertEquals(1, shadowOf(notifManager).allNotifications.size)
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.any { it.triggerAtTime == now + 2 * 3_600_000L })
    }

    @Test
    fun timezoneChangedAndTimeSetAdjustWallClockPreserveUtcAndFireElapsedTriggers() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val noonUtc = Instant.parse("2026-11-30T12:00:00Z").toEpochMilli()
        val oneAmUtc = Instant.parse("2026-11-30T01:00:00Z").toEpochMilli()
        TooDooClockProvider.nowMillisOverride = { oneAmUtc }

        seed(
            id = "rem-wall-clock",
            title = "9am/12pm Wall Clock",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            scheduledAtMillis = noonUtc,
            timezoneAnchor = TooDooStorageKeys.TZ_WALL_CLOCK,
            utcOffsetMinutes = 0,
        )
        seed(
            id = "rem-utc-instant",
            title = "Fixed Instant Event",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            scheduledAtMillis = noonUtc,
            timezoneAnchor = "utc_instant",
            utcOffsetMinutes = 0,
        )

        // Travel to Asia/Tokyo (UTC+9): wall-clock shifts by -9h to preserve 12:00 local, UTC stays 12:00 UTC.
        TimeZone.setDefault(TimeZone.getTimeZone("Asia/Tokyo"))
        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_TIMEZONE_CHANGED))

        val expectedWallMillis = Instant.parse("2026-11-30T03:00:00Z").toEpochMilli()
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val wallRow = store.loadReminder("rem-wall-clock")!!
            val utcRow = store.loadReminder("rem-utc-instant")!!
            assertEquals(expectedWallMillis, wallRow.scheduledAtMillis)
            assertEquals(540, wallRow.utcOffsetMinutes)
            assertEquals(noonUtc, utcRow.scheduledAtMillis)
            assertEquals(540, utcRow.utcOffsetMinutes)
        }

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        val triggerTimes = shadowOf(alarmManager).scheduledAlarms.map { it.triggerAtTime }.toSet()
        assertTrue(triggerTimes.contains(expectedWallMillis))
        assertTrue(triggerTimes.contains(noonUtc))

        // Manual TIME_SET moves clock past expectedWallMillis -> rem-wall-clock fires Due cleanly.
        TooDooClockProvider.nowMillisOverride = { expectedWallMillis + 60_000L }
        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_TIME_CHANGED))

        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            assertEquals(TooDooStorageKeys.STATE_DUE, store.loadReminder("rem-wall-clock")!!.state)
            assertEquals(TooDooStorageKeys.STATE_SCHEDULED, store.loadReminder("rem-utc-instant")!!.state)
        }
    }

    @Test
    fun exactAlarmPermissionStateChangedReRegistersTriggersAndNotifiesHealthCheck() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val now = 1_800_000_000_000L
        TooDooClockProvider.nowMillisOverride = { now }
        ShadowAlarmManager.setCanScheduleExactAlarms(false)

        var healthCallbacks = 0
        TooDooNativeSyncBus.setHealthCheckListener { healthCallbacks += 1 }

        seed(
            id = "rem-exact-perm",
            title = "Exact upgrade test",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            scheduledAtMillis = now + 3_600_000L,
        )

        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        SystemRecoveryReceiver().onReceive(
            context,
            Intent(AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED),
        )

        assertEquals(1, healthCallbacks)
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.any { it.triggerAtTime == now + 3_600_000L })
    }

    @Test
    fun oemGuidanceDetectsSamsungXiaomiOppoAndPixelWithPlaySafeIntents() {
        val cases = listOf(
            "samsung" to "samsung",
            "Xiaomi" to "xiaomi",
            "OPPO" to "oppo",
            "Google" to "pixel",
            "Fairphone" to "android",
        )
        for ((manufacturer, expectedFamily) in cases) {
            ShadowBuild.setManufacturer(manufacturer)
            val status = TooDooHealthCheck.getStatus(context)
            assertEquals(expectedFamily, status["oemManufacturer"])
            val guidance = status["oemGuidance"] as String
            assertTrue("Expected non-blank guidance for $manufacturer", guidance.isNotBlank())

            val candidates = TooDooOemGuidance.candidateSettingsIntents(context, manufacturer, manufacturer)
            assertTrue(candidates.isNotEmpty())
            assertFalse(
                "Must never use disallowed REQUEST_IGNORE_BATTERY_OPTIMIZATIONS",
                candidates.any { it.action == Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS },
            )
        }

        // Verify OEM Xiaomi intent resolution via PackageManager and real openSetting launch.
        ShadowBuild.setManufacturer("Xiaomi")
        val miuiComponent = ComponentName(
            "com.miui.securitycenter",
            "com.miui.permcenter.autostart.AutoStartManagementActivity",
        )
        val resolveInfo = ResolveInfo().apply {
            activityInfo = ActivityInfo().apply {
                packageName = miuiComponent.packageName
                name = miuiComponent.className
            }
        }
        val miuiIntent = Intent().setComponent(miuiComponent)
        @Suppress("DEPRECATION")
        shadowOf(context.packageManager).addResolveInfoForIntent(miuiIntent, resolveInfo)

        TooDooHealthCheck.openSetting(null, context, "batteryOptimizationEnabled")
        val launched = shadowOf(context.applicationContext as Application).nextStartedActivity
        assertNotNull(launched)
        assertEquals(miuiComponent, launched.component)
    }

    @Test
    fun manifestReceiversElapsedBootAlarmRecurringTimezoneAndInexactFallbackWorkCleanly() {
        val pm = context.packageManager
        val actions = listOf(
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED,
        )
        for (act in actions) {
            @Suppress("DEPRECATION")
            val receivers = pm.queryBroadcastReceivers(Intent(act), 0)
            assertTrue(
                "Expected SystemRecoveryReceiver in manifest for $act",
                receivers.any { it.activityInfo.name == SystemRecoveryReceiver::class.java.name },
            )
        }

        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val t0 = Instant.parse("2026-11-30T08:00:00Z").toEpochMilli()
        TooDooClockProvider.nowMillisOverride = { t0 + 5_000L }
        ShadowAlarmManager.setCanScheduleExactAlarms(false)

        // 1. Elapsed ALERT_ALARM during BOOT_COMPLETED must NOT launch FGS, keeping Missed Sticky + Nag safe.
        seed(
            id = "rem-elapsed-boot-alarm",
            title = "Elapsed Alarm At Boot",
            state = TooDooStorageKeys.STATE_SCHEDULED,
            alertMode = TooDooStorageKeys.ALERT_ALARM,
            sticky = true,
            scheduledAtMillis = t0,
            followUpNagMinutes = 10,
            maskLockScreen = true,
        )

        // 2. Recurring Fixed Clock wall_clock item shifted across timezone change.
        val eveningUtc = Instant.parse("2026-11-30T18:00:00Z").toEpochMilli()
        val endUtc = Instant.parse("2026-12-05T18:00:00Z").toEpochMilli()
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            store.upsertReminder(
                NativeReminderRow(
                    id = "rem-rec-tz",
                    title = "Recurring Hydration",
                    notes = null,
                    kind = TooDooStorageKeys.KIND_RECURRING,
                    state = TooDooStorageKeys.STATE_SCHEDULED,
                    alertMode = TooDooStorageKeys.ALERT_NORMAL,
                    sticky = true,
                    scheduledAtMillis = eveningUtc,
                    nextOccurrenceAtMillis = eveningUtc + 60 * 60_000L,
                    snoozedUntilMillis = null,
                    timezoneAnchor = TooDooStorageKeys.TZ_WALL_CLOCK,
                    utcOffsetMinutes = 0,
                    missedCount = 0,
                    followUpNagMinutes = null,
                    followUpNagMaxCount = 5,
                    nagsSentCount = 0,
                    nextNagAtMillis = null,
                    alarmRinging = false,
                    deletedAtMillis = null,
                    preDeleteState = null,
                    createdAtMillis = t0 - 60_000L,
                    updatedAtMillis = t0 - 60_000L,
                ),
                scheduleRule = NativeScheduleRuleRow(
                    reminderId = "rem-rec-tz",
                    intervalValue = 1,
                    intervalUnit = "hours",
                    anchorMode = TooDooStorageKeys.ANCHOR_FIXED_CLOCK,
                    activeHoursStart = null,
                    activeHoursEnd = null,
                    weekdaysMask = null,
                    endAtMillis = endUtc,
                    maxOccurrences = null,
                    issuedOccurrences = 0,
                ),
            )
        }

        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_BOOT_COMPLETED))

        val app = context.applicationContext as Application
        assertNull("BOOT_COMPLETED must never start mediaPlayback FGS", shadowOf(app).nextStartedService)
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val alarmRow = store.loadReminder("rem-elapsed-boot-alarm")!!
            assertEquals(TooDooStorageKeys.STATE_DUE, alarmRow.state)
            assertFalse(alarmRow.alarmRinging)
            assertEquals(t0 + 5_000L + 10 * 60_000L, alarmRow.nextNagAtMillis)
        }
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        @Suppress("DEPRECATION")
        assertTrue(shadowOf(alarmManager).scheduledAlarms.any { it.triggerAtTime == eveningUtc })

        // Shift timezone to Asia/Tokyo (+9h) -> shifts recurring scheduledAt, nextOccurrenceAt, and endAtMillis by -9h.
        TimeZone.setDefault(TimeZone.getTimeZone("Asia/Tokyo"))
        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_TIMEZONE_CHANGED))
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val shifted = store.loadReminder("rem-rec-tz")!!
            val shiftedRule = store.loadScheduleRule("rem-rec-tz")!!
            assertEquals(Instant.parse("2026-11-30T09:00:00Z").toEpochMilli(), shifted.scheduledAtMillis)
            assertEquals(Instant.parse("2026-11-30T10:00:00Z").toEpochMilli(), shifted.nextOccurrenceAtMillis)
            assertEquals(Instant.parse("2026-12-05T09:00:00Z").toEpochMilli(), shiftedRule.endAtMillis)
        }

        // Elapsed recurring slots across MY_PACKAGE_REPLACED coalesce into Missed x2 and arm next future slot.
        TooDooClockProvider.nowMillisOverride = { Instant.parse("2026-11-30T10:05:00Z").toEpochMilli() }
        SystemRecoveryReceiver().onReceive(context, Intent(Intent.ACTION_MY_PACKAGE_REPLACED))
        TooDooNativeStore.openOrCreateForTesting(context).use { store ->
            val coalesced = store.loadReminder("rem-rec-tz")!!
            assertEquals(TooDooStorageKeys.STATE_DUE, coalesced.state)
            assertEquals(2, coalesced.missedCount)
            assertEquals(Instant.parse("2026-11-30T11:00:00Z").toEpochMilli(), coalesced.nextOccurrenceAtMillis)
        }
    }
}
