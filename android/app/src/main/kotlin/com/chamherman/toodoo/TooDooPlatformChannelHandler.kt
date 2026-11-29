package com.chamherman.toodoo

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Stateful MethodChannel and tap-intent handler decoupled from Flutter native library loading. */
class TooDooPlatformChannelHandler(
    private val context: Context,
    private val activityProvider: () -> Activity? = { null },
) {
    private var platformChannel: MethodChannel? = null
    internal var queuedLaunchReminderId: String? = null
        private set
    internal var dartChannelReady: Boolean = false
        private set

    fun onCreateIntent(intent: Intent?, savedInstanceState: Bundle?) {
        if (savedInstanceState == null && intent != null && !isLaunchedFromHistory(intent)) {
            queuedLaunchReminderId = extractAndClearTapReminderId(intent)
        }
    }

    fun onNewIntent(intent: Intent) {
        val reminderId = extractAndClearTapReminderId(intent) ?: return
        dispatchOrQueueNotificationTap(reminderId)
    }

    fun attachChannel(channel: MethodChannel) {
        channel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
        platformChannel = channel
        TooDooNativeSyncBus.setDatabaseListener {
            if (dartChannelReady) {
                platformChannel?.invokeMethod("onDatabaseUpdated", null)
            }
        }
        TooDooNativeSyncBus.setHealthCheckListener {
            if (dartChannelReady) {
                platformChannel?.invokeMethod("onHealthCheckChanged", null)
            }
        }
    }

    fun detachChannel() {
        TooDooNativeSyncBus.setDatabaseListener(null)
        TooDooNativeSyncBus.setHealthCheckListener(null)
        platformChannel?.setMethodCallHandler(null)
        platformChannel = null
        dartChannelReady = false
    }

    fun onPermissionResult(requestCode: Int) {
        if (requestCode == TooDooHealthCheck.REQUEST_CODE_POST_NOTIFICATIONS && dartChannelReady) {
            platformChannel?.invokeMethod("onHealthCheckChanged", null)
        }
    }

    internal fun dispatchOrQueueNotificationTap(reminderId: String) {
        val channel = platformChannel
        if (!dartChannelReady || channel == null) {
            queuedLaunchReminderId = reminderId
            return
        }
        channel.invokeMethod(
            "onNotificationTapped",
            mapOf("reminderId" to reminderId),
            object : MethodChannel.Result {
                override fun success(result: Any?) {}
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    queuedLaunchReminderId = reminderId
                }
                override fun notImplemented() {
                    queuedLaunchReminderId = reminderId
                }
            },
        )
    }

    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "scheduleTrigger" -> {
                    val exact = TooDooAlarmScheduler.scheduleTrigger(
                        context,
                        TriggerRequest.fromMap(call.argsMap()),
                    )
                    result.success(exact)
                }
                "cancelTrigger" -> {
                    TooDooAlarmScheduler.cancelTrigger(context, call.requireReminderId())
                    result.success(null)
                }
                "showNormalNotification",
                "showStickyNotification",
                "sendFollowUpNag" -> {
                    TooDooNotificationHelper.postNotification(
                        context,
                        NotificationPayload.fromMap(call.argsMap()),
                    )
                    result.success(null)
                }
                "startAlarmAlert" -> {
                    val payload = NotificationPayload.fromMap(call.argsMap())
                    if (!payload.silent) {
                        TooDooAlarmPlaybackService.startAlarm(context, payload)
                    } else if (!payload.sticky) {
                        TooDooNotificationHelper.postNotification(context, payload)
                    }
                    result.success(null)
                }
                "stopAlarmAlert" -> {
                    TooDooAlarmPlaybackService.stopReminder(context, call.requireReminderId())
                    result.success(null)
                }
                "cancelNotification" -> {
                    val id = call.requireReminderId()
                    TooDooAlarmPlaybackService.stopReminder(context, id)
                    TooDooNotificationHelper.cancelNotification(context, id)
                    result.success(null)
                }
                "getHealthCheckStatus" -> {
                    result.success(TooDooHealthCheck.getStatus(context))
                }
                "openHealthCheckSetting" -> {
                    val issue = call.argsMap()["issue"] as? String ?: "notificationsDenied"
                    TooDooHealthCheck.openSetting(activityProvider(), context, issue)
                    result.success(null)
                }
                "consumeLaunchReminderId" -> {
                    dartChannelReady = true
                    val id = queuedLaunchReminderId
                    queuedLaunchReminderId = null
                    result.success(id)
                }
                "isEndpointUrlAllowed" -> {
                    val url = (call.argsMap()["url"] as? String).orEmpty()
                    result.success(TooDooNetworkSecurity.isAllowedEndpointUrl(url))
                }
                else -> result.notImplemented()
            }
        } catch (err: IllegalArgumentException) {
            result.error("invalid_args", err.message, null)
        } catch (err: SecurityException) {
            result.error("security_error", err.message, null)
        } catch (err: IllegalStateException) {
            result.error("state_error", err.message, null)
        }
    }

    private fun isLaunchedFromHistory(launchIntent: Intent): Boolean =
        (launchIntent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0

    private fun extractAndClearTapReminderId(sourceIntent: Intent): String? {
        val raw = sourceIntent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
        sourceIntent.removeExtra(TooDooContract.EXTRA_REMINDER_ID)
        return raw?.takeIf { it.isNotEmpty() }
    }

    private fun MethodCall.argsMap(): Map<*, *> =
        arguments as? Map<*, *> ?: emptyMap<String, Any?>()

    private fun MethodCall.requireReminderId(): String =
        TooDooContract.requireReminderId(argsMap()["reminderId"])
}
