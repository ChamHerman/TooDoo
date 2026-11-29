package com.chamherman.toodoo

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Listener callbacks emitted by an active on-device speech recognition session. */
interface OnDeviceSpeechCallbacks {
    fun onPartialTranscript(text: String)
    fun onFinalTranscript(text: String)
    fun onEndOfSpeech()
    fun onSpeechError(status: String, message: String)
}

/** Injectable speech recognizer session so unit tests can verify strict on-device wiring. */
interface OnDeviceRecognizerSession {
    fun startListening(intent: Intent, callbacks: OnDeviceSpeechCallbacks)
    fun stopListening()
    fun destroy()
}

internal class AndroidOnDeviceSpeechSession(
    context: Context,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val speechRecognizerFactory: (Context) -> SpeechRecognizer? = { ctx ->
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            SpeechRecognizer.createOnDeviceSpeechRecognizer(ctx)
        } else {
            null
        }
    },
) : OnDeviceRecognizerSession {
    private val appContext = context.applicationContext
    private var recognizer: SpeechRecognizer? = null

    @Volatile
    private var destroyed = false

    private fun runOnMain(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            action()
        } else {
            mainHandler.post(action)
        }
    }

    internal fun createRecognitionListener(callbacks: OnDeviceSpeechCallbacks): RecognitionListener =
        object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEvent(eventType: Int, params: Bundle?) {}

            override fun onEndOfSpeech() {
                if (destroyed) return
                callbacks.onEndOfSpeech()
            }

            override fun onPartialResults(partialResults: Bundle?) {
                if (destroyed) return
                val text = extractTranscript(partialResults) ?: return
                callbacks.onPartialTranscript(text)
            }

            override fun onResults(results: Bundle?) {
                if (destroyed) return
                val text = extractTranscript(results)
                if (text != null) {
                    callbacks.onFinalTranscript(text)
                } else {
                    callbacks.onSpeechError("idle", "No speech detected. Try again or type manually.")
                }
            }

            override fun onError(error: Int) {
                if (destroyed) return
                val (status, message) = when (error) {
                    SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED,
                    SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE,
                    SpeechRecognizer.ERROR_CANNOT_CHECK_SUPPORT ->
                        "offline_pack_missing" to "Offline speech pack is missing or unsupported on this device."
                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ->
                        "permission_denied" to "Microphone permission is required for dictation."
                    SpeechRecognizer.ERROR_NO_MATCH,
                    SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                        "idle" to "No speech detected. Tap the mic to dictate again or edit manually."
                    else ->
                        "error" to "On-device speech recognizer reported error code $error."
                }
                callbacks.onSpeechError(status, message)
            }
        }

    override fun startListening(intent: Intent, callbacks: OnDeviceSpeechCallbacks) {
        if (destroyed) {
            return
        }
        val instance = speechRecognizerFactory(appContext)
        if (instance == null) {
            callbacks.onSpeechError(
                "offline_pack_missing",
                "On-device speech recognition requires Android 12 or newer.",
            )
            return
        }
        recognizer = instance
        val listener = createRecognitionListener(callbacks)
        runOnMain {
            if (destroyed || recognizer !== instance) {
                return@runOnMain
            }
            instance.setRecognitionListener(listener)
            instance.startListening(intent)
        }
    }

    override fun stopListening() {
        runOnMain {
            if (destroyed) {
                return@runOnMain
            }
            recognizer?.stopListening()
        }
    }

    override fun destroy() {
        destroyed = true
        runOnMain {
            val current = recognizer
            recognizer = null
            current?.destroy()
        }
    }

    private fun extractTranscript(bundle: Bundle?): String? {
        val matches = bundle?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION) ?: return null
        return matches.firstOrNull { it.isNotBlank() }?.trim()
    }
}

/**
 * Strict on-device SpeechRecognizer bridge bound to [TooDooContract.SPEECH_CHANNEL_NAME].
 *
 * Refuses to invoke any cloud-backed SpeechRecognizer when [onDeviceAvailabilityChecker]
 * returns false so voice audio never leaves the device for STT.
 */
class TooDooOnDeviceSpeechBridge(
    context: Context,
    private val activityProvider: () -> Activity? = { null },
    private val onDeviceAvailabilityChecker: (Context) -> Boolean = { ctx ->
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(ctx)
    },
    private val recognizerFactory: (Context) -> OnDeviceRecognizerSession = { ctx ->
        AndroidOnDeviceSpeechSession(ctx)
    },
    private val eventEmitter: ((String, Map<String, Any?>) -> Unit)? = null,
) {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var activeSession: OnDeviceRecognizerSession? = null
    private var stopTimeoutRunnable: Runnable? = null

    companion object {
        const val REQUEST_CODE_RECORD_AUDIO = 3102
        private const val PREFS_NAME = "toodoo_speech_prefs"
        private const val KEY_ASKED_RECORD_AUDIO = "asked_record_audio"
        private const val STOP_CLEANUP_TIMEOUT_MS = 1500L
    }

    fun attachChannel(methodChannel: MethodChannel) {
        methodChannel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
        channel = methodChannel
    }

    fun detachChannel() {
        disposeSession()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQUEST_CODE_RECORD_AUDIO) {
            return
        }
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            startListening()
        } else {
            emitStatus("permission_denied", "Microphone permission denied. Enable it in App Settings or type manually.")
        }
    }

    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startListening" -> result.success(startListening())
            "stopListening" -> {
                stopListening()
                result.success(null)
            }
            "openOfflineSpeechPackSettings" -> {
                openOfflineSpeechPackSettings()
                result.success(null)
            }
            "openAppSettings" -> {
                openAppSettings()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun startListening(): String {
        val hasAudioPermission = ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasAudioPermission) {
            val activeActivity = activityProvider()?.takeIf { !it.isFinishing && !it.isDestroyed }
            if (activeActivity != null) {
                val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                val alreadyAsked = prefs.getBoolean(KEY_ASKED_RECORD_AUDIO, false)
                val canShowRationale = ActivityCompat.shouldShowRequestPermissionRationale(
                    activeActivity,
                    Manifest.permission.RECORD_AUDIO,
                )
                if (!alreadyAsked || canShowRationale) {
                    prefs.edit().putBoolean(KEY_ASKED_RECORD_AUDIO, true).apply()
                    ActivityCompat.requestPermissions(
                        activeActivity,
                        arrayOf(Manifest.permission.RECORD_AUDIO),
                        REQUEST_CODE_RECORD_AUDIO,
                    )
                    emitStatus("permission_pending", null)
                    return "permission_pending"
                }
            }
            emitStatus("permission_denied", "Microphone permission denied. Enable it in App Settings or type manually.")
            return "permission_denied"
        }

        if (!onDeviceAvailabilityChecker(appContext)) {
            emitStatus(
                "offline_pack_missing",
                "Offline speech pack not installed on this device. Install it in system settings or type manually.",
            )
            return "offline_pack_missing"
        }

        disposeSession()
        val session = recognizerFactory(appContext)
        activeSession = session
        var resultingStatus = "listening"
        var syncErrorStatus: String? = null

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
            )
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
        }

        var insideStartCall = true
        session.startListening(
            intent,
            object : OnDeviceSpeechCallbacks {
                override fun onPartialTranscript(text: String) {
                    if (activeSession !== session || !canEmitEvents()) return
                    emitEvent(
                        "onSpeechResult",
                        mapOf("transcript" to text, "isFinal" to false),
                    )
                }

                override fun onFinalTranscript(text: String) {
                    if (activeSession !== session || !canEmitEvents()) return
                    cancelPendingStopTimeout()
                    emitEvent(
                        "onSpeechResult",
                        mapOf("transcript" to text, "isFinal" to true),
                    )
                    disposeSession()
                    emitStatus("idle", null)
                }

                override fun onEndOfSpeech() {
                    // Android fires onEndOfSpeech before onResults; keep the session alive
                    // until onResults or onError completes.
                }

                override fun onSpeechError(status: String, message: String) {
                    if (activeSession !== session) return
                    if (insideStartCall) {
                        syncErrorStatus = status
                        resultingStatus = status
                    }
                    disposeSession()
                    if (canEmitEvents()) {
                        emitStatus(status, message)
                    }
                }
            },
        )
        insideStartCall = false

        val resolvedSyncError = syncErrorStatus
        if (resolvedSyncError == null && activeSession === session && canEmitEvents()) {
            emitStatus("listening", null)
        } else if (resolvedSyncError != null) {
            resultingStatus = resolvedSyncError
        }
        return resultingStatus
    }

    private fun stopListening() {
        val currentSession = activeSession ?: run {
            if (canEmitEvents()) {
                emitStatus("idle", null)
            }
            return
        }
        cancelPendingStopTimeout()
        currentSession.stopListening()
        val timeout = Runnable {
            if (activeSession === currentSession) {
                disposeSession()
                if (canEmitEvents()) {
                    emitStatus("idle", null)
                }
            }
        }
        stopTimeoutRunnable = timeout
        mainHandler.postDelayed(timeout, STOP_CLEANUP_TIMEOUT_MS)
    }

    private fun openOfflineSpeechPackSettings() {
        launchFirstResolvableActivity(
            listOf(
                Intent(Settings.ACTION_VOICE_INPUT_SETTINGS),
                buildAppDetailsIntent(),
            ),
        )
    }

    private fun openAppSettings() {
        launchFirstResolvableActivity(listOf(buildAppDetailsIntent()))
    }

    private fun buildAppDetailsIntent(): Intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.fromParts("package", appContext.packageName, null)
        }

    private fun launchFirstResolvableActivity(candidates: List<Intent>) {
        val activeActivity = activityProvider()?.takeIf { !it.isFinishing && !it.isDestroyed }
        for (intent in candidates) {
            val resolved = Intent(intent)
            if (activeActivity == null) {
                resolved.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            try {
                if (activeActivity != null) {
                    activeActivity.startActivity(resolved)
                } else {
                    appContext.startActivity(resolved)
                }
                return
            } catch (_: RuntimeException) {
                // Try the next candidate intent without failing the MethodChannel call.
            }
        }
    }

    private fun cancelPendingStopTimeout() {
        stopTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        stopTimeoutRunnable = null
    }

    private fun disposeSession() {
        cancelPendingStopTimeout()
        val session = activeSession
        activeSession = null
        session?.destroy()
    }

    private fun canEmitEvents(): Boolean = channel != null || eventEmitter != null

    private fun emitStatus(status: String, message: String?) {
        if (!canEmitEvents()) return
        val payload = linkedMapOf<String, Any?>("status" to status)
        if (message != null) {
            payload["message"] = message
        }
        emitEvent("onSpeechStatus", payload)
    }

    private fun emitEvent(method: String, payload: Map<String, Any?>) {
        val emitter = eventEmitter
        if (emitter != null) {
            emitter(method, payload)
            return
        }
        channel?.invokeMethod(method, payload)
    }
}
