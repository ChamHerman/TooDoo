package com.chamherman.toodoo

import android.app.Activity
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlarmManager
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmAndNotificationBridgeTest {
    private lateinit var context: Context

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        TooDooBackgroundRunner.executorOverride = Executor { runnable -> runnable.run() }
        TooDooNotificationHelper.resetChannelCacheForTesting()
    }

    @After
    fun tearDown() {
        TooDooBackgroundRunner.executorOverride = null
    }

    @Test
    fun manifestEnforcesPlaySafePermissionsAndSdkTargets() {
        val packageInfo = context.packageManager.getPackageInfo(
            context.packageName,
            PackageManager.GET_PERMISSIONS,
        )
        val appInfo = packageInfo.applicationInfo!!
        assertEquals(31, appInfo.minSdkVersion)
        assertEquals(36, appInfo.targetSdkVersion)

        val permissions = packageInfo.requestedPermissions?.toSet().orEmpty()
        val expected = setOf(
            "android.permission.SCHEDULE_EXACT_ALARM",
            "android.permission.POST_NOTIFICATIONS",
            "android.permission.RECEIVE_BOOT_COMPLETED",
            "android.permission.VIBRATE",
            "android.permission.WAKE_LOCK",
            "android.permission.RECORD_AUDIO",
            "android.permission.FOREGROUND_SERVICE",
            "android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK",
        )
        assertTrue("Missing required permissions: ${expected - permissions}", permissions.containsAll(expected))
        assertFalse(permissions.contains("android.permission.USE_EXACT_ALARM"))
        assertFalse(permissions.contains("android.permission.USE_FULL_SCREEN_INTENT"))
        assertFalse(permissions.contains("android.permission.FOREGROUND_SERVICE_SPECIAL_USE"))
        assertFalse(permissions.contains("android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS"))
    }

    @Test
    fun alarmSchedulerUsesExactWhenAllowedFallsBackWhenRevokedAndCancelsDistinctIds() {
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val shadowAlarm = shadowOf(alarmManager)

        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        val usedExact = TooDooAlarmScheduler.scheduleTrigger(
            context = context,
            request = TriggerRequest(
                reminderId = "rem-exact",
                title = "Pay TARUMT fees",
                triggerAtMillis = 1_800_000_000_000L,
                alertMode = "alarm",
                sticky = true,
                chimeId = "classic_beep",
                vibrationOnly = false,
                maskOnLockScreen = false,
            ),
        )
        assertTrue(usedExact)

        ShadowAlarmManager.setCanScheduleExactAlarms(false)
        val usedExactFallback = TooDooAlarmScheduler.scheduleTrigger(
            context = context,
            request = TriggerRequest(
                reminderId = "rem-fallback",
                title = "Stretch break",
                triggerAtMillis = 1_800_000_060_000L,
                alertMode = "normal",
                sticky = false,
                chimeId = "soft_pulse",
                vibrationOnly = true,
                maskOnLockScreen = true,
            ),
        )
        assertFalse(usedExactFallback)

        @Suppress("DEPRECATION")
        val scheduledTimes = shadowAlarm.scheduledAlarms.map { it.triggerAtTime }
        assertTrue(scheduledTimes.contains(1_800_000_000_000L))
        assertTrue(scheduledTimes.contains(1_800_000_060_000L))

        TooDooAlarmScheduler.cancelTrigger(context, "rem-exact")
        @Suppress("DEPRECATION")
        val remainingTimes = shadowAlarm.scheduledAlarms.map { it.triggerAtTime }
        assertFalse(remainingTimes.contains(1_800_000_000_000L))
        assertTrue(remainingTimes.contains(1_800_000_060_000L))
    }

    @Test
    fun notificationsRespectLockScreenPrivacyVibrateChannelAlarmHeadsUpAndCollisionFreeTags() {
        val privateTrigger = Intent(context, AlarmTriggerReceiver::class.java).apply {
            action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "AaAa")
            putExtra(TooDooContract.EXTRA_TITLE, "Confidential clinic visit")
            putExtra(TooDooContract.EXTRA_ALERT_MODE, "normal")
            putExtra(TooDooContract.EXTRA_STICKY, false)
            putExtra(TooDooContract.EXTRA_MASK_LOCK_SCREEN, true)
            putExtra(TooDooContract.EXTRA_CHIME_ID, "classic_beep")
            putExtra(TooDooContract.EXTRA_VIBRATION_ONLY, false)
        }
        AlarmTriggerReceiver().onReceive(context, privateTrigger)

        // Intentionally pick a string whose 32-bit JVM hashCode equals "AaAa".hashCode() ("BBBB").
        val alarmPayload = NotificationPayload(
            reminderId = "BBBB",
            title = "Loud unmasked alarm",
            alertMode = "alarm",
            sticky = true,
            missedCount = 3,
            silent = false,
            maskOnLockScreen = false,
            lockScreenTitle = "1 Reminder Due",
            chimeId = "phosphor_bell",
            vibrationOnly = true,
        )
        TooDooNotificationHelper.postNotification(context, alarmPayload)

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val posted = shadowOf(notificationManager).allNotifications
        assertEquals(2, posted.size)

        val privateNotif = posted.first {
            shadowOf(it.contentIntent).savedIntent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID) == "AaAa"
        }
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, privateNotif.visibility)
        assertNotNull(privateNotif.publicVersion)
        assertEquals(
            "1 Reminder Due",
            privateNotif.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )
        assertEquals(
            "Confidential clinic visit",
            privateNotif.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )

        val alarmNotif = posted.first {
            shadowOf(it.contentIntent).savedIntent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID) == "BBBB"
        }
        assertEquals(NotificationCompat.VISIBILITY_PUBLIC, alarmNotif.visibility)
        assertNull(alarmNotif.publicVersion)
        assertEquals(TooDooContract.CHANNEL_ALARM_VIBRATE, alarmNotif.channelId)
        assertEquals(Notification.CATEGORY_ALARM, alarmNotif.category)
        assertEquals(
            "TooDoo · Missed ×3",
            alarmNotif.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString(),
        )

        TooDooNotificationHelper.cancelNotification(context, "AaAa")
        assertEquals(1, shadowOf(notificationManager).allNotifications.size)
    }

    @Test
    fun healthCheckReportsStatusAndBuildsPlaySafeSettingsIntents() {
        ShadowAlarmManager.setCanScheduleExactAlarms(false)

        val status = TooDooHealthCheck.getStatus(context)
        assertFalse(status["exactAlarmsAllowed"] as Boolean)

        val exactIntent = TooDooHealthCheck.buildSettingIntent(context, "exactAlarmsDenied")
        assertEquals(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, exactIntent.action)

        val notifIntent = TooDooHealthCheck.buildSettingIntent(context, "notificationsDenied")
        assertEquals(Settings.ACTION_APP_NOTIFICATION_SETTINGS, notifIntent.action)
        assertEquals(context.packageName, notifIntent.getStringExtra(Settings.EXTRA_APP_PACKAGE))

        val batteryIntent = TooDooHealthCheck.buildSettingIntent(context, "batteryOptimizationEnabled")
        assertTrue(
            batteryIntent.action == Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS ||
                batteryIntent.action == Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        )
    }

    @Test
    @Config(sdk = [31])
    fun healthCheckNotificationsBranchHandlesApi31WithoutPostNotificationsPermission() {
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        val status = TooDooHealthCheck.getStatus(context)
        assertTrue(status["notificationsGranted"] as Boolean)
        assertTrue(status["exactAlarmsAllowed"] as Boolean)
    }

    @Test
    fun launchIntentTapIsConsumedOnceAndHandlerValidatesMethodCallsCleanly() {
        val launchIntent = Intent(context, Activity::class.java).apply {
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-launch-1")
        }
        val activity = Robolectric.buildActivity(Activity::class.java, launchIntent).create().get()
        val handler = TooDooPlatformChannelHandler(
            context = activity,
            activityProvider = { activity },
        )
        handler.onCreateIntent(activity.intent, null)

        // Warm tap before Dart readiness buffers neatly without dropping.
        assertFalse(handler.dartChannelReady)
        val warmBeforeReady = Intent(context, Activity::class.java).apply {
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-warm-early")
        }
        handler.onNewIntent(warmBeforeReady)

        var launchResult: Any? = null
        handler.handleMethodCall(
            MethodCall("consumeLaunchReminderId", null),
            object : MethodChannel.Result {
                override fun success(result: Any?) { launchResult = result }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                override fun notImplemented() {}
            },
        )
        assertEquals("rem-warm-early", launchResult)
        assertTrue(handler.dartChannelReady)
        assertFalse(activity.intent.hasExtra(TooDooContract.EXTRA_REMINDER_ID))

        // Invalid missing reminderId produces invalid_args error cleanly.
        var errorCodeReceived: String? = null
        handler.handleMethodCall(
            MethodCall("cancelTrigger", emptyMap<String, Any?>()),
            object : MethodChannel.Result {
                override fun success(result: Any?) {}
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    errorCodeReceived = errorCode
                }
                override fun notImplemented() {}
            },
        )
        assertEquals("invalid_args", errorCodeReceived)

        // History relaunch does not replay old intent.
        val historyIntent = Intent(context, Activity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-stale")
        }
        val historyHandler = TooDooPlatformChannelHandler(context = context)
        historyHandler.onCreateIntent(historyIntent, null)
        var historyResult: Any? = "unset"
        historyHandler.handleMethodCall(
            MethodCall("consumeLaunchReminderId", null),
            object : MethodChannel.Result {
                override fun success(result: Any?) { historyResult = result }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                override fun notImplemented() {}
            },
        )
        assertNull(historyResult)
    }
}
