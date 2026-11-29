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

private class AndroidOnDeviceSpeechSession(
    context: Context,
) : OnDeviceRecognizerSession {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null

    override fun startListening(intent: Intent, callbacks: OnDeviceSpeechCallbacks) {
        val instance = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            SpeechRecognizer.createOnDeviceSpeechRecognizer(appContext)
        } else {
            callbacks.onSpeechError(
                "offline_pack_missing",
                "On-device speech recognition requires Android 12 or newer.",
            )
            return
        }
        recognizer = instance
        instance.setRecognitionListener(
            object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {}
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEvent(eventType: Int, params: Bundle?) {}

                override fun onEndOfSpeech() {
                    callbacks.onEndOfSpeech()
                }

                override fun onPartialResults(partialResults: Bundle?) {
                    val text = extractTranscript(partialResults) ?: return
                    callbacks.onPartialTranscript(text)
                }

                override fun onResults(results: Bundle?) {
                    val text = extractTranscript(results)
                    if (text != null) {
                        callbacks.onFinalTranscript(text)
                    } else {
                        callbacks.onSpeechError("idle", "No speech detected. Try again or type manually.")
                    }
                }

                override fun onError(error: Int) {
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
            },
        )
        mainHandler.post {
            instance.startListening(intent)
        }
    }

    override fun stopListening() {
        mainHandler.post {
            recognizer?.stopListening()
        }
    }

    override fun destroy() {
        val current = recognizer
        recognizer = null
        if (current != null) {
            mainHandler.post {
                current.destroy()
            }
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
    private var channel: MethodChannel? = null
    private var activeSession: OnDeviceRecognizerSession? = null

    companion object {
        const val REQUEST_CODE_RECORD_AUDIO = 3102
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
            emitStatus("idle", "Microphone granted. Tap mic to start dictation.")
        } else {
            emitStatus("permission_denied", "Microphone permission denied. Enable it in Settings or type manually.")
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
            else -> result.notImplemented()
        }
    }

    private fun startListening(): String {
        val hasAudioPermission = ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasAudioPermission) {
            activityProvider()?.let { activity ->
                ActivityCompat.requestPermissions(
                    activity,
                    arrayOf(Manifest.permission.RECORD_AUDIO),
                    REQUEST_CODE_RECORD_AUDIO,
                )
            }
            emitStatus("permission_denied", "Allow microphone access for on-device dictation.")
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
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
            )
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
        }
        emitStatus("listening", null)
        session.startListening(
            intent,
            object : OnDeviceSpeechCallbacks {
                override fun onPartialTranscript(text: String) {
                    emitEvent(
                        "onSpeechResult",
                        mapOf("transcript" to text, "isFinal" to false),
                    )
                }

                override fun onFinalTranscript(text: String) {
                    emitEvent(
                        "onSpeechResult",
                        mapOf("transcript" to text, "isFinal" to true),
                    )
                    disposeSession()
                    emitStatus("idle", null)
                }

                override fun onEndOfSpeech() {
                    emitStatus("idle", null)
                }

                override fun onSpeechError(status: String, message: String) {
                    disposeSession()
                    emitStatus(status, message)
                }
            },
        )
        return "listening"
    }

    private fun stopListening() {
        activeSession?.stopListening()
        disposeSession()
        emitStatus("idle", null)
    }

    private fun openOfflineSpeechPackSettings() {
        val voiceSettingsIntent = Intent(Settings.ACTION_VOICE_INPUT_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            appContext.startActivity(voiceSettingsIntent)
        } catch (_: RuntimeException) {
            val fallbackIntent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.fromParts("package", appContext.packageName, null)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            appContext.startActivity(fallbackIntent)
        }
    }

    private fun disposeSession() {
        activeSession?.destroy()
        activeSession = null
    }

    private fun emitStatus(status: String, message: String?) {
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
