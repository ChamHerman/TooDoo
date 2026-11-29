package com.chamherman.toodoo

import android.content.Intent
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** Thin Android host Activity enforcing edge-to-edge layout and delegating channel/tap handling. */
class MainActivity : FlutterActivity() {
    private val channelHandler by lazy {
        TooDooPlatformChannelHandler(
            context = this,
            activityProvider = { this },
        )
    }

    private val secureStorageHandler by lazy {
        TooDooSecureStorageChannelHandler(KeystoreSecureStorage(this))
    }

    private val speechBridge by lazy {
        TooDooOnDeviceSpeechBridge(
            context = this,
            activityProvider = { this },
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        configureLowGlareEdgeToEdge()
        channelHandler.onCreateIntent(intent, savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        channelHandler.onNewIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        channelHandler.attachChannel(MethodChannel(messenger, TooDooContract.CHANNEL_NAME))
        secureStorageHandler.attachChannel(
            MethodChannel(messenger, TooDooContract.SECURE_STORAGE_CHANNEL_NAME),
        )
        speechBridge.attachChannel(
            MethodChannel(messenger, TooDooContract.SPEECH_CHANNEL_NAME),
        )
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        channelHandler.detachChannel()
        secureStorageHandler.detachChannel()
        speechBridge.detachChannel()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        channelHandler.onPermissionResult(requestCode)
        speechBridge.onPermissionResult(requestCode, grantResults)
    }

    private fun configureLowGlareEdgeToEdge() {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            @Suppress("DEPRECATION")
            window.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            window.navigationBarColor = Color.TRANSPARENT
        }
        window.isNavigationBarContrastEnforced = false
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }
    }
}
