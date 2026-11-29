package com.chamherman.toodoo

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.Looper
import android.provider.Settings
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

private class FakeRecognizerSession : OnDeviceRecognizerSession {
    var startedIntent: Intent? = null
    var stopped = false
    var destroyed = false
    var emitSyncErrorOnStart: Pair<String, String>? = null
    var listener: OnDeviceSpeechCallbacks? = null

    override fun startListening(intent: Intent, callbacks: OnDeviceSpeechCallbacks) {
        startedIntent = intent
        listener = callbacks
        emitSyncErrorOnStart?.let { (status, message) ->
            callbacks.onSpeechError(status, message)
        }
    }

    override fun stopListening() {
        stopped = true
    }

    override fun destroy() {
        destroyed = true
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class OnDeviceSpeechBridgeTest {
    private lateinit var context: Context
    private lateinit var activity: Activity

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        activity = Robolectric.buildActivity(Activity::class.java).create().get()
        shadowOf(context.applicationContext as Application).grantPermissions(Manifest.permission.RECORD_AUDIO)
        context.getSharedPreferences("toodoo_speech_prefs", Context.MODE_PRIVATE).edit().clear().commit()
    }

    private fun invoke(
        bridge: TooDooOnDeviceSpeechBridge,
        method: String,
        args: Any? = null,
    ): Any? {
        var resultValue: Any? = null
        bridge.handleMethodCall(
            MethodCall(method, args),
            object : MethodChannel.Result {
                override fun success(result: Any?) { resultValue = result }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                override fun notImplemented() {}
            },
        )
        return resultValue
    }

    @Test
    fun reportsOfflinePackMissingWithZeroCloudFallbackWhenOnDeviceSttUnavailable() {
        var factoryCalled = false
        val emitted = mutableListOf<Pair<String, Map<*, *>>>()
        val bridge = TooDooOnDeviceSpeechBridge(
            context = context,
            activityProvider = { activity },
            onDeviceAvailabilityChecker = { false },
            recognizerFactory = {
                factoryCalled = true
                FakeRecognizerSession()
            },
            eventEmitter = { method, args -> emitted.add(method to args) },
        )

        val status = invoke(bridge, "startListening")
        assertEquals("offline_pack_missing", status)
        assertFalse("Must never create recognizer when on-device STT unavailable", factoryCalled)
        assertTrue(emitted.any { it.first == "onSpeechStatus" && it.second["status"] == "offline_pack_missing" })

        invoke(bridge, "openOfflineSpeechPackSettings")
        val settingsIntent = shadowOf(activity).nextStartedActivity
            ?: shadowOf(context.applicationContext as Application).nextStartedActivity
        assertNotNull(settingsIntent)
        assertTrue(
            settingsIntent.action == Settings.ACTION_VOICE_INPUT_SETTINGS ||
                settingsIntent.action == Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        )
    }

    @Test
    fun streamsTranscriptsWithoutPrematureEndOfSpeechIdleAndSupportsManualStopFlush() {
        val fakeSession = FakeRecognizerSession()
        val emitted = mutableListOf<Pair<String, Map<*, *>>>()
        val bridge = TooDooOnDeviceSpeechBridge(
            context = context,
            activityProvider = { activity },
            onDeviceAvailabilityChecker = { true },
            recognizerFactory = { fakeSession },
            eventEmitter = { method, args -> emitted.add(method to args) },
        )

        val startStatus = invoke(bridge, "startListening")
        assertEquals("listening", startStatus)
        assertNotNull(fakeSession.startedIntent)
        assertTrue(fakeSession.startedIntent!!.getBooleanExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, false))

        fakeSession.listener!!.onPartialTranscript("remind me pay tar umt")
        // onEndOfSpeech arrives before onResults on Android and must NOT emit premature "idle".
        fakeSession.listener!!.onEndOfSpeech()
        assertFalse(emitted.any { it.first == "onSpeechStatus" && it.second["status"] == "idle" })

        // stopListening must stop without immediately destroying before onFinalTranscript arrives.
        invoke(bridge, "stopListening")
        assertTrue(fakeSession.stopped)
        assertFalse(fakeSession.destroyed)

        fakeSession.listener!!.onFinalTranscript("remind me pay tar umt fees in 20m")
        assertTrue(
            emitted.any {
                it.first == "onSpeechResult" &&
                    it.second["transcript"] == "remind me pay tar umt fees in 20m" &&
                    it.second["isFinal"] == true
            },
        )
        assertTrue(fakeSession.destroyed)
        assertTrue(emitted.any { it.first == "onSpeechStatus" && it.second["status"] == "idle" })
    }

    @Test
    fun ignoresStaleSessionCallbacksAndPreservesSyncStartErrors() {
        val firstSession = FakeRecognizerSession()
        val secondSession = FakeRecognizerSession().apply {
            emitSyncErrorOnStart = "offline_pack_missing" to "Pack missing"
        }
        val sessions = ArrayDeque(listOf(firstSession, secondSession))
        val emitted = mutableListOf<Pair<String, Map<*, *>>>()
        val bridge = TooDooOnDeviceSpeechBridge(
            context = context,
            activityProvider = { activity },
            onDeviceAvailabilityChecker = { true },
            recognizerFactory = { sessions.removeFirst() },
            eventEmitter = { method, args -> emitted.add(method to args) },
        )

        assertEquals("listening", invoke(bridge, "startListening"))
        // Start a second session that synchronously reports offline_pack_missing.
        assertEquals("offline_pack_missing", invoke(bridge, "startListening"))

        // Late callback from firstSession after replacement must be ignored completely.
        val countBeforeStale = emitted.size
        firstSession.listener!!.onFinalTranscript("stale transcript")
        assertEquals(countBeforeStale, emitted.size)
    }

    @Test
    fun handlesPermissionRequestResumeOnGrantAndPermanentDenialAppSettings() {
        shadowOf(context.applicationContext as Application).denyPermissions(Manifest.permission.RECORD_AUDIO)
        val fakeSession = FakeRecognizerSession()
        val emitted = mutableListOf<Pair<String, Map<*, *>>>()
        val bridge = TooDooOnDeviceSpeechBridge(
            context = context,
            activityProvider = { activity },
            onDeviceAvailabilityChecker = { true },
            recognizerFactory = { fakeSession },
            eventEmitter = { method, args -> emitted.add(method to args) },
        )

        // First prompt must request RECORD_AUDIO without flashing "permission_denied".
        assertEquals("permission_pending", invoke(bridge, "startListening"))
        assertFalse(emitted.any { it.second["status"] == "permission_denied" })

        // Granting permission automatically starts dictation.
        shadowOf(context.applicationContext as Application).grantPermissions(Manifest.permission.RECORD_AUDIO)
        bridge.onPermissionResult(
            TooDooOnDeviceSpeechBridge.REQUEST_CODE_RECORD_AUDIO,
            intArrayOf(PackageManager.PERMISSION_GRANTED),
        )
        assertNotNull(fakeSession.startedIntent)
        assertTrue(emitted.any { it.second["status"] == "listening" })

        // Simulate permanent denial: second denial emits permission_denied and openAppSettings launches settings.
        shadowOf(context.applicationContext as Application).denyPermissions(Manifest.permission.RECORD_AUDIO)
        assertEquals("permission_denied", invoke(bridge, "startListening"))
        invoke(bridge, "openAppSettings")
        val appSettingsIntent = shadowOf(activity).nextStartedActivity
        assertNotNull(appSettingsIntent)
        assertEquals(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, appSettingsIntent.action)
    }

    @Test
    fun productionAndroidSpeechSessionExtractsBundlesAndMapsErrorsUsingOnDeviceRecognizer() {
        val events = mutableListOf<String>()
        var invokedRecognizer: SpeechRecognizer? = null
        val session = AndroidOnDeviceSpeechSession(
            context = context,
            speechRecognizerFactory = { ctx ->
                SpeechRecognizer.createOnDeviceSpeechRecognizer(ctx).also {
                    invokedRecognizer = it
                }
            },
        )
        val callbacks = object : OnDeviceSpeechCallbacks {
            override fun onPartialTranscript(text: String) { events.add("partial:$text") }
            override fun onFinalTranscript(text: String) { events.add("final:$text") }
            override fun onEndOfSpeech() { events.add("eos") }
            override fun onSpeechError(status: String, message: String) { events.add("err:$status") }
        }
        val listener = session.createRecognitionListener(callbacks)
        listener.onPartialResults(
            Bundle().apply {
                putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf("pay fees"))
            },
        )
        listener.onEndOfSpeech()
        listener.onResults(
            Bundle().apply {
                putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf("pay TAR UMT fees"))
            },
        )
        listener.onError(SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE)
        listener.onError(SpeechRecognizer.ERROR_SPEECH_TIMEOUT)

        assertEquals(
            listOf(
                "partial:pay fees",
                "eos",
                "final:pay TAR UMT fees",
                "err:offline_pack_missing",
                "err:idle",
            ),
            events,
        )

        session.startListening(Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH), callbacks)
        shadowOf(Looper.getMainLooper()).idle()
        assertNotNull(invokedRecognizer)

        // Ignored once destroyed.
        session.destroy()
        shadowOf(Looper.getMainLooper()).idle()
        listener.onResults(
            Bundle().apply {
                putStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf("after destroy"))
            },
        )
        assertFalse(events.contains("final:after destroy"))
    }
}
