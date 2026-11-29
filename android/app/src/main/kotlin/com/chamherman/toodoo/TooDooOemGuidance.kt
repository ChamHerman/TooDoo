package com.chamherman.toodoo

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings

/** Manufacturer-specific background restriction & autostart metadata (Play-safe Settings intents). */
data class OemGuidance(
    val manufacturerKey: String,
    val instruction: String,
)

/** Resolves Samsung, Xiaomi, Oppo, Pixel, and stock Android power guidance and Play-safe deep-link intents. */
object TooDooOemGuidance {
    fun resolve(
        manufacturer: String = Build.MANUFACTURER.orEmpty(),
        brand: String = Build.BRAND.orEmpty(),
    ): OemGuidance {
        val signature = "${manufacturer.trim()} ${brand.trim()}".lowercase()
        return when {
            "samsung" in signature -> OemGuidance(
                manufacturerKey = "samsung",
                instruction = "Samsung One UI: Open Battery settings and set TooDoo to Unrestricted, and exclude it from Sleeping apps.",
            )
            "xiaomi" in signature || "redmi" in signature || "poco" in signature -> OemGuidance(
                manufacturerKey = "xiaomi",
                instruction = "Xiaomi MIUI/HyperOS: Enable Autostart and set Battery saver to No restrictions in App info.",
            )
            "oppo" in signature || "realme" in signature || "oneplus" in signature -> OemGuidance(
                manufacturerKey = "oppo",
                instruction = "Oppo ColorOS: Enable Allow background activity and Auto-launch under App battery management.",
            )
            "google" in signature -> OemGuidance(
                manufacturerKey = "pixel",
                instruction = "Pixel / Android: Set TooDoo App battery usage to Unrestricted for reliable alarms.",
            )
            else -> OemGuidance(
                manufacturerKey = "android",
                instruction = "Android Battery Settings: Set TooDoo Battery usage to Unrestricted for reliable alarms.",
            )
        }
    }

    /**
     * Ordered Play-safe battery & autostart intents for the current manufacturer, always
     * falling back to standard Android battery optimization settings and app details.
     */
    fun candidateSettingsIntents(
        context: Context,
        manufacturer: String = Build.MANUFACTURER.orEmpty(),
        brand: String = Build.BRAND.orEmpty(),
    ): List<Intent> {
        val guidance = resolve(manufacturer, brand)
        val vendorIntents = when (guidance.manufacturerKey) {
            "samsung" -> listOf(
                componentIntent(
                    "com.samsung.android.lool",
                    "com.samsung.android.sm.battery.ui.BatteryActivity",
                ),
                componentIntent(
                    "com.samsung.android.sm",
                    "com.samsung.android.sm.battery.ui.BatteryActivity",
                ),
            )
            "xiaomi" -> listOf(
                componentIntent(
                    "com.miui.securitycenter",
                    "com.miui.permcenter.autostart.AutoStartManagementActivity",
                ),
                componentIntent(
                    "com.miui.powerkeeper",
                    "com.miui.powerkeeper.ui.HiddenAppsConfigActivity",
                ).apply {
                    putExtra("package_name", context.packageName)
                    putExtra("package_label", "TooDoo")
                },
            )
            "oppo" -> listOf(
                componentIntent(
                    "com.coloros.safecenter",
                    "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                ),
                componentIntent(
                    "com.oplus.battery",
                    "com.oplus.powermanager.fuelgaue.PowerUsageModelActivity",
                ),
            )
            else -> emptyList()
        }

        val packageUri = Uri.parse("package:${context.packageName}")
        return vendorIntents + listOf(
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri),
        )
    }

    private fun componentIntent(pkg: String, cls: String): Intent =
        Intent().setComponent(ComponentName(pkg, cls))
}
