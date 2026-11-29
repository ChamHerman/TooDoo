package com.chamherman.toodoo

import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Short-lived mediaPlayback foreground service for loud USAGE_ALARM alerts.
 * Strictly auto-silences after 60 seconds into a silent Sticky notification + Follow-Up Nag.
 */
class TooDooAlarmPlaybackService : Service() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val activePayloads = linkedMapOf<String, NotificationPayload>()
    private var audioDriver: AlarmAudioDriver? = null
    private val timeoutRunnable = Runnable { silenceActiveAlarmsOnTimeout() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        runningInstance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP_ALARM_SERVICE) {
            val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
            if (reminderId.isNullOrEmpty()) {
                silenceAndStopForegroundOnly()
            } else {
                stopForReminder(reminderId)
            }
            return START_NOT_STICKY
        }

        val payload = intent?.let { NotificationPayload.fromIntent(it) }
        if (payload == null) {
            silenceAndStopForegroundOnly()
            return START_NOT_STICKY
        }

        val notification = TooDooNotificationHelper.buildDueNotification(
            context = this,
            payload = payload,
            isRinging = true,
        )
        // Avoid showing duplicate tagged Due/Sticky notification alongside the ringing FGS notification.
        val notifManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notifManager.cancel(payload.reminderId, TooDooContract.DUE_NOTIFICATION_ID)

        ServiceCompat.startForeground(
            this,
            TooDooContract.DUE_NOTIFICATION_ID,
            notification,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
        )

        synchronized(lock) {
            activePayloads[payload.reminderId] = payload
            audioDriver?.stop()
            val driver = audioDriverFactory()
            audioDriver = driver
            driver.start(this, payload.chimeId, payload.vibrationOnly)

            mainHandler.removeCallbacks(timeoutRunnable)
            if (autoScheduleTimeout) {
                mainHandler.postDelayed(timeoutRunnable, AUTO_SILENCE_TIMEOUT_MS)
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        synchronized(lock) {
            mainHandler.removeCallbacks(timeoutRunnable)
            audioDriver?.stop()
            audioDriver = null
            activePayloads.clear()
        }
        if (runningInstance === this) {
            runningInstance = null
        }
        super.onDestroy()
    }

    /** Synchronously simulates the 60-second auto-silence timeout for Seam 2 Robolectric tests. */
    fun handleSixtySecondTimeoutForTesting() {
        silenceActiveAlarmsOnTimeout()
    }

    fun stopForReminder(reminderId: String) {
        val nextActive: NotificationPayload?
        synchronized(lock) {
            activePayloads.remove(reminderId)
            nextActive = activePayloads.values.lastOrNull()
            if (nextActive == null) {
                mainHandler.removeCallbacks(timeoutRunnable)
                audioDriver?.stop()
                audioDriver = null
            } else {
                audioDriver?.stop()
                val driver = audioDriverFactory()
                audioDriver = driver
                driver.start(this, nextActive.chimeId, nextActive.vibrationOnly)
            }
        }

        if (nextActive == null) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else {
            val nextNotif = TooDooNotificationHelper.buildDueNotification(
                context = this,
                payload = nextActive,
                isRinging = true,
            )
            ServiceCompat.startForeground(
                this,
                TooDooContract.DUE_NOTIFICATION_ID,
                nextNotif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
        }
    }

    private fun silenceAndStopForegroundOnly() {
        synchronized(lock) {
            mainHandler.removeCallbacks(timeoutRunnable)
            audioDriver?.stop()
            audioDriver = null
            activePayloads.clear()
        }
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun silenceActiveAlarmsOnTimeout() {
        val timedOut = synchronized(lock) {
            mainHandler.removeCallbacks(timeoutRunnable)
            audioDriver?.stop()
            audioDriver = null
            val snapshot = activePayloads.values.toList()
            activePayloads.clear()
            snapshot
        }

        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()

        if (timedOut.isEmpty()) return

        val store = TooDooNativeStore.openIfExists(applicationContext)
        try {
            timedOut.forEach { fallbackPayload ->
                val startGen = TooDooStickyGuard.generationFor(applicationContext, fallbackPayload.reminderId)
                val silentPayload = if (store != null) {
                    TooDooNativeReconciler.silenceAlarmAfterTimeout(
                        context = applicationContext,
                        store = store,
                        reminderId = fallbackPayload.reminderId,
                    )
                } else if (fallbackPayload.sticky) {
                    fallbackPayload.copy(silent = true)
                } else {
                    null
                }

                if (silentPayload != null) {
                    TooDooStickyGuard.postIfNotCancelled(applicationContext, startGen, silentPayload)
                }
            }
        } finally {
            store?.close()
        }
        TooDooNativeSyncBus.notifyDatabaseChanged()
    }

    companion object {
        const val AUTO_SILENCE_TIMEOUT_MS = 60_000L
        const val ACTION_START_ALARM = "com.chamherman.toodoo.action.START_ALARM"
        const val ACTION_STOP_ALARM_SERVICE = "com.chamherman.toodoo.action.STOP_ALARM_SERVICE"

        @Volatile
        var audioDriverFactory: () -> AlarmAudioDriver = { TooDooChimeAudioDriver() }

        @Volatile
        var autoScheduleTimeout: Boolean = true

        @Volatile
        private var runningInstance: TooDooAlarmPlaybackService? = null

        fun buildStartIntent(context: Context, payload: NotificationPayload): Intent =
            Intent(context, TooDooAlarmPlaybackService::class.java).apply {
                action = ACTION_START_ALARM
                data = TooDooContract.reminderDataUri(payload.reminderId)
                identifier = payload.reminderId
                payload.writeExtras(this)
            }

        fun startAlarm(context: Context, payload: NotificationPayload) {
            ContextCompat.startForegroundService(context, buildStartIntent(context, payload))
        }

        fun stopReminder(context: Context, reminderId: String) {
            runningInstance?.stopForReminder(reminderId)
        }
    }
}
