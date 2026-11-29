package com.chamherman.toodoo

import android.content.Intent
import android.os.Bundle
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Thin Android host Activity enforcing edge-to-edge layout, tap deep-links, and MethodChannel bridging. */
class MainActivity : FlutterActivity() {
    private var platformChannel: MethodChannel? = null
    private var pendingLaunchReminderId: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }
        super.onCreate(savedInstanceState)
        pendingLaunchReminderId = intent?.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID) ?: return
        val channel = platformChannel
        if (channel != null) {
            channel.invokeMethod("onNotificationTapped", mapOf("reminderId" to reminderId))
        } else {
            pendingLaunchReminderId = reminderId
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TooDooContract.CHANNEL_NAME)
        channel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
        platformChannel = channel
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "scheduleTrigger" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val exact = TooDooAlarmScheduler.scheduleTrigger(
                        this,
                        TriggerRequest.fromMap(args),
                    )
                    result.success(exact)
                }
                "cancelTrigger" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val id = args["reminderId"] as? String
                        ?: throw IllegalArgumentException("reminderId required")
                    TooDooAlarmScheduler.cancelTrigger(this, id)
                    result.success(null)
                }
                "showNormalNotification",
                "showStickyNotification",
                "sendFollowUpNag",
                "startAlarmAlert" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    TooDooNotificationHelper.postNotification(
                        this,
                        NotificationPayload.fromMap(args),
                    )
                    result.success(null)
                }
                "cancelNotification",
                "stopAlarmAlert" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val id = args["reminderId"] as? String
                        ?: throw IllegalArgumentException("reminderId required")
                    TooDooNotificationHelper.cancelNotification(this, id)
                    result.success(null)
                }
                "getHealthCheckStatus" -> {
                    result.success(TooDooHealthCheck.getStatus(this))
                }
                "openHealthCheckSetting" -> {
                    val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                    val issue = args["issue"] as? String ?: "notificationsDenied"
                    TooDooHealthCheck.openSetting(this, this, issue)
                    result.success(null)
                }
                "consumeLaunchReminderId" -> {
                    val id = pendingLaunchReminderId
                    pendingLaunchReminderId = null
                    result.success(id)
                }
                else -> result.notImplemented()
            }
        } catch (err: IllegalArgumentException) {
            result.error("invalid_args", err.message, null)
        }
    }
}
