package com.chamherman.toodoo

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.provider.Settings
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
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

private class FakeRecognizerSession : OnDeviceRecognizerSession {
    var startedIntent: Intent? = null
    var stopped = false
    var destroyed = false
    var listener: OnDeviceSpeechCallbacks? = null

    override fun startListening(intent: Intent, callbacks: OnDeviceSpeechCallbacks) {
        startedIntent = intent
        listener = callbacks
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
        val settingsIntent = shadowOf(context.applicationContext as Application).nextStartedActivity
        assertNotNull(settingsIntent)
        assertTrue(
            settingsIntent.action == Settings.ACTION_VOICE_INPUT_SETTINGS ||
                settingsIntent.action == Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        )
    }

    @Test
    fun streamsPartialAndFinalTranscriptStrictlyOnDeviceAndStopsCleanly() {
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
        assertTrue(fakeSession.startedIntent!!.getBooleanExtra(android.speech.RecognizerIntent.EXTRA_PREFER_OFFLINE, false))

        fakeSession.listener!!.onPartialTranscript("remind me pay tar umt")
        fakeSession.listener!!.onFinalTranscript("remind me pay tar umt fees in 20m")

        assertTrue(
            emitted.any {
                it.first == "onSpeechResult" &&
                    it.second["transcript"] == "remind me pay tar umt" &&
                    it.second["isFinal"] == false
            },
        )
        assertTrue(
            emitted.any {
                it.first == "onSpeechResult" &&
                    it.second["transcript"] == "remind me pay tar umt fees in 20m" &&
                    it.second["isFinal"] == true
            },
        )
        assertTrue(fakeSession.destroyed)

        bridge.detachChannel()
        assertNull(fakeSession.startedIntent?.let { null })
    }
}
