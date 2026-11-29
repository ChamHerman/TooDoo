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
 * Maintains independent 60-second auto-silence timers per reminder, preserves
 * displaced concurrent Alarm notifications in the shade, and offloads SQLite
 * handoff work onto [TooDooBackgroundRunner].
 */
class TooDooAlarmPlaybackService : Service() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val activePayloads = linkedMapOf<String, NotificationPayload>()
    private val timeoutRunnables = mutableMapOf<String, Runnable>()
    private var foregroundReminderId: String? = null
    private var audioDriver: AlarmAudioDriver? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        synchronized(stateLock) {
            runningInstance = this
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP_ALARM_SERVICE) {
            val reminderId = intent.getStringExtra(TooDooContract.EXTRA_REMINDER_ID)?.trim()
            if (reminderId.isNullOrEmpty()) {
                stopAllForegroundOnly()
            } else {
                stopForReminder(reminderId)
            }
            return START_NOT_STICKY
        }

        val payload = intent?.let { NotificationPayload.fromIntent(it) }
        if (payload == null) {
            stopAllForegroundOnly()
            return START_NOT_STICKY
        }

        val canceledBeforeStart = synchronized(stateLock) {
            pendingStopIds.remove(payload.reminderId)
        }

        val notifManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val displacedPayload: NotificationPayload?
        synchronized(lock) {
            val prevId = foregroundReminderId
            displacedPayload = if (prevId != null && prevId != payload.reminderId) {
                activePayloads[prevId]
            } else {
                null
            }
            foregroundReminderId = payload.reminderId
            activePayloads[payload.reminderId] = payload
        }

        if (displacedPayload != null) {
            TooDooNotificationHelper.postNotification(this, displacedPayload, isRinging = true)
        }
        // Clear any separate tagged notification for the new foreground owner so only one alert shows.
        notifManager.cancel(payload.reminderId, TooDooContract.DUE_NOTIFICATION_ID)

        val foregroundNotif = TooDooNotificationHelper.buildDueNotification(
            context = this,
            payload = payload,
            isRinging = true,
        )
        // Always satisfy startForeground before potentially stopping on an already-canceled intent.
        ServiceCompat.startForeground(
            this,
            TooDooContract.DUE_NOTIFICATION_ID,
            foregroundNotif,
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
        )

        if (canceledBeforeStart) {
            stopForReminder(payload.reminderId)
            return START_NOT_STICKY
        }

        synchronized(lock) {
            startAudioDriverLocked(payload)
            timeoutRunnables.remove(payload.reminderId)?.let { mainHandler.removeCallbacks(it) }
            val timeoutTask = Runnable { silenceReminderOnTimeout(payload.reminderId) }
            timeoutRunnables[payload.reminderId] = timeoutTask
            if (autoScheduleTimeout) {
                mainHandler.postDelayed(timeoutTask, AUTO_SILENCE_TIMEOUT_MS)
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        synchronized(lock) {
            timeoutRunnables.values.forEach { mainHandler.removeCallbacks(it) }
            timeoutRunnables.clear()
            audioDriver?.stop()
            audioDriver = null
            activePayloads.clear()
            foregroundReminderId = null
        }
        synchronized(stateLock) {
            if (runningInstance === this) {
                runningInstance = null
            }
        }
        super.onDestroy()
    }

    /**
     * Synchronously simulates the 60-second auto-silence timeout for Seam 2 Robolectric tests.
     * Passing null silences all currently active ringing reminders cleanly.
     */
    fun handleSixtySecondTimeoutForTesting(reminderId: String? = null) {
        val targetIds = if (reminderId != null) {
            listOf(reminderId)
        } else {
            synchronized(lock) { activePayloads.keys.toList() }
        }
        targetIds.forEach { silenceReminderOnTimeout(it) }
    }

    fun stopForReminder(reminderId: String) {
        removeActiveAndRebalanceForeground(reminderId, notifyDisplacedCancel = true)
    }

    private fun startAudioDriverLocked(payload: NotificationPayload) {
        audioDriver?.stop()
        val driver = audioDriverFactory()
        audioDriver = driver
        driver.start(this, payload.chimeId, payload.vibrationOnly)
    }

    private fun removeActiveAndRebalanceForeground(
        reminderId: String,
        notifyDisplacedCancel: Boolean,
    ): NotificationPayload? {
        val removedPayload: NotificationPayload?
        val nextActive: NotificationPayload?
        val wasForegroundOwner: Boolean
        synchronized(lock) {
            removedPayload = activePayloads.remove(reminderId)
            timeoutRunnables.remove(reminderId)?.let { mainHandler.removeCallbacks(it) }
            wasForegroundOwner = foregroundReminderId == reminderId
            nextActive = activePayloads.values.lastOrNull()
            if (nextActive == null) {
                foregroundReminderId = null
                audioDriver?.stop()
                audioDriver = null
            } else if (wasForegroundOwner) {
                foregroundReminderId = nextActive.reminderId
                startAudioDriverLocked(nextActive)
            }
        }

        val notifManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (notifyDisplacedCancel && !wasForegroundOwner) {
            notifManager.cancel(reminderId, TooDooContract.DUE_NOTIFICATION_ID)
        }

        if (nextActive == null) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else if (wasForegroundOwner) {
            notifManager.cancel(nextActive.reminderId, TooDooContract.DUE_NOTIFICATION_ID)
            val promotedNotif = TooDooNotificationHelper.buildDueNotification(
                context = this,
                payload = nextActive,
                isRinging = true,
            )
            ServiceCompat.startForeground(
                this,
                TooDooContract.DUE_NOTIFICATION_ID,
                promotedNotif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
        }
        return removedPayload
    }

    private fun stopAllForegroundOnly() {
        val extraIds: List<String>
        synchronized(lock) {
            extraIds = activePayloads.keys.filter { it != foregroundReminderId }
            timeoutRunnables.values.forEach { mainHandler.removeCallbacks(it) }
            timeoutRunnables.clear()
            audioDriver?.stop()
            audioDriver = null
            activePayloads.clear()
            foregroundReminderId = null
        }
        val notifManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        extraIds.forEach { notifManager.cancel(it, TooDooContract.DUE_NOTIFICATION_ID) }
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun silenceReminderOnTimeout(reminderId: String) {
        val fallbackPayload = removeActiveAndRebalanceForeground(
            reminderId = reminderId,
            notifyDisplacedCancel = false,
        ) ?: return

        TooDooBackgroundRunner.runWork {
            val appCtx = applicationContext
            val startGen = TooDooStickyGuard.generationFor(appCtx, reminderId)
            val store = TooDooNativeStore.openIfExists(appCtx)
            val silentPayload = if (store != null) {
                store.use { s ->
                    TooDooNativeReconciler.silenceAlarmAfterTimeout(
                        context = appCtx,
                        store = s,
                        reminderId = reminderId,
                    )
                }
            } else if (fallbackPayload.sticky) {
                fallbackPayload.copy(silent = true)
            } else {
                null
            }

            if (silentPayload != null) {
                TooDooStickyGuard.postIfNotCancelled(appCtx, startGen, silentPayload)
            }
            TooDooNativeSyncBus.notifyDatabaseChanged()
        }
    }

    companion object {
        const val AUTO_SILENCE_TIMEOUT_MS = 60_000L
        const val ACTION_START_ALARM = "com.chamherman.toodoo.action.START_ALARM"
        const val ACTION_STOP_ALARM_SERVICE = "com.chamherman.toodoo.action.STOP_ALARM_SERVICE"

        private val stateLock = Any()
        private val pendingStopIds = hashSetOf<String>()
        private val companionMainHandler = Handler(Looper.getMainLooper())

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
            synchronized(stateLock) {
                pendingStopIds.remove(payload.reminderId)
            }
            ContextCompat.startForegroundService(context, buildStartIntent(context, payload))
        }

        fun stopReminder(context: Context, reminderId: String) {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                val instance = synchronized(stateLock) {
                    val running = runningInstance
                    if (running == null) {
                        pendingStopIds.add(reminderId)
                    }
                    running
                }
                instance?.stopForReminder(reminderId)
            } else {
                synchronized(stateLock) {
                    pendingStopIds.add(reminderId)
                }
                companionMainHandler.post {
                    val instance = synchronized(stateLock) { runningInstance }
                    instance?.stopForReminder(reminderId)
                }
            }
        }
    }
}
