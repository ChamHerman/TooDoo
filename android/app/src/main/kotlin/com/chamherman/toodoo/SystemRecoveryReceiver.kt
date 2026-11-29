package com.chamherman.toodoo

import android.app.AlarmManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Recovers AlarmManager registrations, timezone anchors, and Sticky notifications after system events. */
class SystemRecoveryReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action !in SUPPORTED_ACTIONS) return

        TooDooBackgroundRunner.runAsync(this) {
            val store = TooDooNativeStore.openIfExists(context)
            if (store != null) {
                store.use { s ->
                    TooDooNativeReconciler.reconcileAllAfterSystemEvent(
                        context = context,
                        store = s,
                        action = action,
                    )
                }
                TooDooNativeSyncBus.notifyDatabaseChanged()
            }
            if (action == AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED) {
                TooDooNativeSyncBus.notifyHealthCheckChanged()
            }
        }
    }

    companion object {
        private val SUPPORTED_ACTIONS = setOf(
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            AlarmManager.ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED,
        )
    }
}
