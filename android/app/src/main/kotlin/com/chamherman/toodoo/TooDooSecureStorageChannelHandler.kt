package com.chamherman.toodoo

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.GeneralSecurityException
import java.security.ProviderException
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/** Handles MethodChannel calls for hardware-backed BYOK SecureStorage on a dedicated IO executor. */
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
        val executor = executorOverride ?: defaultExecutor
        executor.execute {
            try {
                val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
                val outcome: Any? = when (call.method) {
                    "writeSecret" -> {
                        val key = requireKey(args)
                        val value = (args["value"] as? String)
                            ?: throw IllegalArgumentException("secret value required")
                        secureStorage.writeSecret(key, value)
                        null
                    }
                    "readSecret" -> secureStorage.readSecret(requireKey(args))
                    "deleteSecret" -> {
                        secureStorage.deleteSecret(requireKey(args))
                        null
                    }
                    "deleteAllSecrets" -> {
                        secureStorage.deleteAllSecrets()
                        null
                    }
                    else -> {
                        postToMain { result.notImplemented() }
                        return@execute
                    }
                }
                postToMain { result.success(outcome) }
            } catch (err: IllegalArgumentException) {
                postToMain { result.error("invalid_args", err.message, null) }
            } catch (err: GeneralSecurityException) {
                postToMain { result.error("security_error", err.message, null) }
            } catch (err: ProviderException) {
                postToMain { result.error("security_error", err.message, null) }
            } catch (err: SecurityException) {
                postToMain { result.error("security_error", err.message, null) }
            } catch (err: IllegalStateException) {
                postToMain { result.error("state_error", err.message, null) }
            } catch (err: Throwable) {
                postToMain { result.error("storage_error", err.message ?: "unexpected error", null) }
            }
        }
    }

    private fun requireKey(args: Map<*, *>): String =
        KeystoreSecureStorage.requireCleanKey(args["key"] as? String)

    private fun postToMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    companion object {
        private val defaultExecutor: Executor = Executors.newSingleThreadExecutor()

        @Volatile
        var executorOverride: Executor? = null
    }
}
