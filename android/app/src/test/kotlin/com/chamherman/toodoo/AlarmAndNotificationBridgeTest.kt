package com.chamherman.toodoo

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlarmManager

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AlarmAndNotificationBridgeTest {
    private lateinit var context: Context

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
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
    }

    @Test
    fun alarmSchedulerUsesExactWhenAllowedAndFallsBackWhenRevoked() {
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
        val scheduledExact = shadowAlarm.nextScheduledAlarm
        assertNotNull(scheduledExact)
        assertEquals(1_800_000_000_000L, scheduledExact!!.triggerAtTime)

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
        assertNotNull(shadowAlarm.nextScheduledAlarm)
    }

    @Test
    fun triggerReceiverPostsNotificationRespectingLockScreenPrivacyAndDeepLinkExtra() {
        val intent = Intent(context, AlarmTriggerReceiver::class.java).apply {
            action = AlarmTriggerReceiver.ACTION_ALARM_TRIGGER
            putExtra(TooDooContract.EXTRA_REMINDER_ID, "rem-private-1")
            putExtra(TooDooContract.EXTRA_TITLE, "Confidential clinic visit")
            putExtra(TooDooContract.EXTRA_ALERT_MODE, "normal")
            putExtra(TooDooContract.EXTRA_STICKY, false)
            putExtra(TooDooContract.EXTRA_MASK_LOCK_SCREEN, true)
            putExtra(TooDooContract.EXTRA_CHIME_ID, "classic_beep")
            putExtra(TooDooContract.EXTRA_VIBRATION_ONLY, false)
        }

        AlarmTriggerReceiver().onReceive(context, intent)

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val posted = shadowOf(notificationManager).allNotifications
        assertEquals(1, posted.size)
        val notification = posted.single()
        assertEquals(NotificationCompat.VISIBILITY_PRIVATE, notification.visibility)
        assertNotNull(notification.publicVersion)
        assertEquals(
            "1 Reminder Due",
            notification.publicVersion.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )
        assertEquals(
            "Confidential clinic visit",
            notification.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
        )

        val launchIntent = shadowOf(notification.contentIntent).savedIntent
        assertEquals("rem-private-1", launchIntent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID))
    }

    @Test
    fun healthCheckReportsStatusAndBuildsSettingsIntentsSafely() {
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
            batteryIntent.action == Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS ||
                batteryIntent.action == Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS,
        )
    }
}
