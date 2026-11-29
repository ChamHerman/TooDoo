package com.chamherman.toodoo

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.GeneralSecurityException

/** Handles MethodChannel calls for hardware-backed BYOK SecureStorage without blocking UI. */
class TooDooSecureStorageChannelHandler(
    private val secureStorage: KeystoreSecureStorage,
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null

    fun attachChannel(methodChannel: MethodChannel) {
        methodChannel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
        channel = methodChannel
    }

    fun detachChannel() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        TooDooBackgroundRunner.runWork {
            try {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val outcome: Any? = when (call.method) {
                    "writeSecret" -> {
                        val key = KeystoreSecureStorage.requireCleanKey(args["key"] as? String)
                        val value = (args["value"] as? String)
                            ?: throw IllegalArgumentException("secret value required")
                        secureStorage.writeSecret(key, value)
                        null
                    }
                    "readSecret" -> {
                        val key = KeystoreSecureStorage.requireCleanKey(args["key"] as? String)
                        secureStorage.readSecret(key)
                    }
                    "deleteSecret" -> {
                        val key = KeystoreSecureStorage.requireCleanKey(args["key"] as? String)
                        secureStorage.deleteSecret(key)
                        null
                    }
                    "deleteAllSecrets" -> {
                        secureStorage.deleteAllSecrets()
                        null
                    }
                    else -> {
                        postToMain { result.notImplemented() }
                        return@runWork
                    }
                }
                postToMain { result.success(outcome) }
            } catch (err: IllegalArgumentException) {
                postToMain { result.error("invalid_args", err.message, null) }
            } catch (err: GeneralSecurityException) {
                postToMain { result.error("security_error", err.message, null) }
            } catch (err: IllegalStateException) {
                postToMain { result.error("state_error", err.message, null) }
            }
        }
    }

    private fun postToMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }
}
