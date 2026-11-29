package com.chamherman.toodoo

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat

/** Checks OS permission/power gates for Health Check and launches safe Settings intents. */
object TooDooHealthCheck {
    const val REQUEST_CODE_POST_NOTIFICATIONS = 3101
    private const val PREFS_NAME = "toodoo_health_prefs"
    private const val KEY_ASKED_NOTIF = "asked_post_notifications"

    fun getStatus(context: Context): Map<String, Any> {
        val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val notificationsGranted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED && notifManager.areNotificationsEnabled()
        } else {
            notifManager.areNotificationsEnabled()
        }

        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val exactAlarmsAllowed = alarmManager.canScheduleExactAlarms()

        val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        val batteryOptimizationExempt = powerManager.isIgnoringBatteryOptimizations(context.packageName)
        val oemGuidance = TooDooOemGuidance.resolve()

        return mapOf(
            "notificationsGranted" to notificationsGranted,
            "exactAlarmsAllowed" to exactAlarmsAllowed,
            "batteryOptimizationExempt" to batteryOptimizationExempt,
            "oemManufacturer" to oemGuidance.family,
            "oemDisplayName" to oemGuidance.displayName,
            "oemGuidance" to oemGuidance.instruction,
        )
    }

    fun openSetting(activity: Activity?, context: Context, issue: String) {
        val activeActivity = activity?.takeIf { !it.isFinishing && !it.isDestroyed }
        if (issue == "notificationsDenied" &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            activeActivity != null
        ) {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            val alreadyAsked = prefs.getBoolean(KEY_ASKED_NOTIF, false)
            val canShowRationale = ActivityCompat.shouldShowRequestPermissionRationale(
                activeActivity,
                Manifest.permission.POST_NOTIFICATIONS,
            )
            if (!alreadyAsked || canShowRationale) {
                prefs.edit().putBoolean(KEY_ASKED_NOTIF, true).apply()
                ActivityCompat.requestPermissions(
                    activeActivity,
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    REQUEST_CODE_POST_NOTIFICATIONS,
                )
                return
            }
        }

        if (issue == "batteryOptimizationEnabled") {
            val resolvable = TooDooOemGuidance.candidateSettingsIntents(context)
                .filter { it.resolveActivity(context.packageManager) != null }
                .ifEmpty { listOf(buildAppDetailsIntent(context)) }
            for (candidate in resolvable) {
                if (tryStartIntent(activeActivity, context, candidate)) {
                    return
                }
            }
            return
        }

        val primaryIntent = buildSettingIntent(context, issue)
        val targetIntent = if (primaryIntent.resolveActivity(context.packageManager) != null) {
            primaryIntent
        } else {
            buildAppDetailsIntent(context)
        }
        launchSafely(activeActivity, context, targetIntent)
    }

    fun buildSettingIntent(context: Context, issue: String): Intent {
        val packageUri = Uri.parse("package:${context.packageName}")
        return when (issue) {
            "exactAlarmsDenied" -> Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, packageUri)
            "batteryOptimizationEnabled" -> {
                TooDooOemGuidance.candidateSettingsIntents(context)
                    .firstOrNull { it.resolveActivity(context.packageManager) != null }
                    ?: buildAppDetailsIntent(context)
            }
            else -> Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            }
        }
    }

    private fun buildAppDetailsIntent(context: Context): Intent =
        Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${context.packageName}"),
        )

    private fun tryStartIntent(activity: Activity?, context: Context, intent: Intent): Boolean {
        return try {
            if (activity != null) {
                activity.startActivity(intent)
            } else {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(intent)
            }
            true
        } catch (_: ActivityNotFoundException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    private fun launchSafely(activity: Activity?, context: Context, intent: Intent) {
        if (!tryStartIntent(activity, context, intent)) {
            launchAppDetailsFallback(activity, context)
        }
    }

    private fun launchAppDetailsFallback(activity: Activity?, context: Context) {
        val fallback = buildAppDetailsIntent(context)
        try {
            if (activity != null) {
                activity.startActivity(fallback)
            } else {
                fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(fallback)
            }
        } catch (_: RuntimeException) {
            // No Settings handler available in host environment.
        }
    }
}
