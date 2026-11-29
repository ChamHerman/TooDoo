package com.chamherman.toodoo

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.xmlpull.v1.XmlPullParser
import java.io.File
import java.security.GeneralSecurityException
import java.security.ProviderException
import java.util.concurrent.Executor
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class KeystoreAndNetworkSecurityTest {
    private lateinit var context: Context
    private lateinit var storage: KeystoreSecureStorage

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        TooDooBackgroundRunner.executorOverride = Executor { runnable -> runnable.run() }
        TooDooSecureStorageChannelHandler.executorOverride = Executor { runnable -> runnable.run() }
        context.getSharedPreferences(KeystoreSecureStorage.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()
        val testKey: SecretKey = SecretKeySpec(ByteArray(32) { i -> (i + 7).toByte() }, "AES")
        storage = KeystoreSecureStorage(
            context = context,
            customKeyProvider = { testKey },
        )
    }

    @After
    fun tearDown() {
        TooDooBackgroundRunner.executorOverride = null
        TooDooSecureStorageChannelHandler.executorOverride = null
        context.getSharedPreferences(KeystoreSecureStorage.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()
        context.deleteDatabase(TooDooNativeStore.DATABASE_NAME)
    }

    @Test
    fun keystoreSecureStorageEncryptsWithFreshIvRejectsTamperingOrCorruptBase64AndNeverTouchesSqlite() {
        storage.writeSecret("byok_api_key", "sk-secret-alpha-1234")
        storage.writeSecret("byok_org_token", "org-secret-beta-5678")

        assertEquals("sk-secret-alpha-1234", storage.readSecret("byok_api_key"))
        assertEquals("org-secret-beta-5678", storage.readSecret("byok_org_token"))

        // Verify stored SharedPreferences blob is encrypted (ciphertext != plaintext) and random IV differs across writes.
        val prefs = context.getSharedPreferences(KeystoreSecureStorage.PREFS_NAME, Context.MODE_PRIVATE)
        val rawFirst = prefs.all.values.joinToString("|")
        assertFalse(rawFirst.contains("sk-secret-alpha-1234"))
        assertFalse(rawFirst.contains("org-secret-beta-5678"))

        val storedBlobA = prefs.getString("secret_byok_api_key", null)!!
        storage.writeSecret("byok_api_key", "sk-secret-alpha-1234")
        val storedBlobB = prefs.getString("secret_byok_api_key", null)!!
        assertNotEquals("Each AES-GCM write must generate a fresh random IV", storedBlobA, storedBlobB)
        assertEquals("sk-secret-alpha-1234", storage.readSecret("byok_api_key"))

        // Tampered or AAD-swapped ciphertext fails AES-GCM authentication tag cleanly.
        prefs.edit().putString("secret_swapped", storedBlobB).commit()
        assertThrows(GeneralSecurityException::class.java) {
            storage.readSecret("swapped")
        }

        // Corrupt Base64 throws GeneralSecurityException (maps to security_error, never invalid_args).
        prefs.edit().putString("secret_corrupt", "!!!not-valid-base64!!!").commit()
        assertThrows(GeneralSecurityException::class.java) {
            storage.readSecret("corrupt")
        }

        // Verify secrets never leak into SQLite database.
        assertFalse(context.databaseList().contains(TooDooNativeStore.DATABASE_NAME))

        // Delete one secret preserves others; deleteAll wipes all secrets cleanly.
        storage.deleteSecret("byok_api_key")
        assertNull(storage.readSecret("byok_api_key"))
        assertEquals("org-secret-beta-5678", storage.readSecret("byok_org_token"))

        storage.deleteAllSecrets()
        assertNull(storage.readSecret("byok_org_token"))
    }

    @Test
    fun secureStorageChannelRoutesErrorsCleanlyNeverHangsOnProviderExceptionAndValidatesKeys() {
        val handler = TooDooSecureStorageChannelHandler(storage)

        fun invoke(
            targetHandler: TooDooSecureStorageChannelHandler = handler,
            method: String,
            args: Map<String, Any?>? = null,
        ): Pair<Any?, String?> {
            var value: Any? = null
            var errorCode: String? = null
            targetHandler.handleMethodCall(
                MethodCall(method, args),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        value = result
                    }

                    override fun error(code: String, errorMessage: String?, errorDetails: Any?) {
                        errorCode = code
                    }

                    override fun notImplemented() {
                        errorCode = "not_implemented"
                    }
                },
            )
            return value to errorCode
        }

        val (_, writeErr) = invoke(method = "writeSecret", args = mapOf("key" to "api_key", "value" to "sk-live-99"))
        assertNull(writeErr)
        assertEquals("sk-live-99" to null, invoke(method = "readSecret", args = mapOf("key" to "api_key")))

        // Corrupt ciphertext returns security_error rather than invalid_args.
        context.getSharedPreferences(KeystoreSecureStorage.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString("secret_api_key", "***bad***")
            .commit()
        val (_, corruptErr) = invoke(method = "readSecret", args = mapOf("key" to "api_key"))
        assertEquals("security_error", corruptErr)

        val (_, deleteErr) = invoke(method = "deleteSecret", args = mapOf("key" to "api_key"))
        assertNull(deleteErr)
        assertEquals(null to null, invoke(method = "readSecret", args = mapOf("key" to "api_key")))

        invoke(method = "writeSecret", args = mapOf("key" to "tok1", "value" to "v1"))
        invoke(method = "deleteAllSecrets")
        assertEquals(null to null, invoke(method = "readSecret", args = mapOf("key" to "tok1")))

        val (_, invalidErr) = invoke(method = "writeSecret", args = mapOf("key" to "  ", "value" to "v1"))
        assertEquals("invalid_args", invalidErr)

        // ProviderException / hardware Keystore outage must report security_error and never hang Dart futures.
        val failingStorage = KeystoreSecureStorage(
            context = context,
            customKeyProvider = { throw ProviderException("StrongBox key unavailable") },
        )
        val failingHandler = TooDooSecureStorageChannelHandler(failingStorage)
        val (_, providerErr) = invoke(
            targetHandler = failingHandler,
            method = "writeSecret",
            args = mapOf("key" to "k", "value" to "v"),
        )
        assertEquals("security_error", providerErr)
    }

    @Test
    fun networkSecurityConfigXmlAndEndpointChannelRejectPublicHttpAllowsHttpsAndPermitsLoopbackAndRfc1918() {
        // Compiled network_security_config.xml must deny global cleartext and allow strictly local domains.
        var baseCleartext: String? = null
        var domainCleartext: String? = null
        val allowedCleartextDomains = mutableListOf<String>()
        context.resources.getXml(R.xml.network_security_config).use { parser ->
            while (parser.eventType != XmlPullParser.END_DOCUMENT) {
                if (parser.eventType == XmlPullParser.START_TAG) {
                    when (parser.name) {
                        "base-config" -> baseCleartext = parser.getAttributeValue(null, "cleartextTrafficPermitted")
                        "domain-config" -> domainCleartext = parser.getAttributeValue(null, "cleartextTrafficPermitted")
                        "domain" -> allowedCleartextDomains.add(parser.nextText().trim())
                    }
                }
                parser.next()
            }
        }
        assertEquals("false", baseCleartext)
        assertEquals("true", domainCleartext)
        assertEquals(listOf("localhost", "127.0.0.1", "::1", "10.0.2.2"), allowedCleartextDomains)

        // HTTPS allowed universally; embedded credentials, invalid ports, and malformed URIs return false safely.
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("https://api.openai.com/v1/chat/completions"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("https://192.168.1.50:11434/api/chat"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("not a valid :: uri"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("https://user:pass@api.openai.com/v1"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("https://api.openai.com:99999/v1"))

        // HTTP strictly permitted ONLY for loopback (including expanded/mapped IPv6) & RFC1918 private LAN ranges.
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://localhost:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://127.0.0.1:8080/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://[::1]:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://[::0:1]:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://[0:0:0:0:0:0:0:1]:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://[::ffff:192.168.1.10]:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://10.0.0.5:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://172.16.0.10:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://172.31.255.254:11434/v1"))
        assertTrue(TooDooNetworkSecurity.isAllowedEndpointUrl("http://192.168.1.42:11434/v1"))

        // Public remote http:// and out-of-range 172.x / metadata IPs MUST be rejected.
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://api.openai.com/v1"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://example.com"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://8.8.8.8:8080"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://172.15.255.1:11434"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://172.32.0.1:11434"))
        assertFalse(TooDooNetworkSecurity.isAllowedEndpointUrl("http://169.254.169.254/latest"))

        // Platform channel exposes isEndpointUrlAllowed to Flutter.
        val platformHandler = TooDooPlatformChannelHandler(context)
        var channelResult: Any? = null
        platformHandler.handleMethodCall(
            MethodCall("isEndpointUrlAllowed", mapOf("url" to "http://api.openai.com/v1")),
            object : MethodChannel.Result {
                override fun success(result: Any?) { channelResult = result }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                override fun notImplemented() {}
            },
        )
        assertEquals(false, channelResult)
    }

    @Test
    fun manifestAndDataExtractionRulesHardenPlayComplianceAndZeroDisallowedPermissions() {
        @Suppress("DEPRECATION")
        val pkgInfo = context.packageManager.getPackageInfo(
            context.packageName,
            PackageManager.GET_PERMISSIONS,
        )
        val appInfo = context.applicationInfo
        assertTrue(
            "allowBackup must be disabled for Play privacy & Keystore hygiene",
            (appInfo.flags and ApplicationInfo.FLAG_ALLOW_BACKUP) == 0,
        )
        assertTrue(
            "usesCleartextTraffic flag must be false",
            (appInfo.flags and ApplicationInfo.FLAG_USES_CLEARTEXT_TRAFFIC) == 0,
        )

        val excludedDomains = mutableListOf<String>()
        context.resources.getXml(R.xml.data_extraction_rules).use { parser ->
            while (parser.eventType != XmlPullParser.END_DOCUMENT) {
                if (parser.eventType == XmlPullParser.START_TAG && parser.name == "exclude") {
                    excludedDomains.add(
                        "${parser.getAttributeValue(null, "domain")}:${parser.getAttributeValue(null, "path")}",
                    )
                }
                parser.next()
            }
        }
        assertTrue(excludedDomains.contains("sharedpref:toodoo_secure_storage.xml"))
        assertTrue(excludedDomains.contains("database:."))

        val declared = pkgInfo.requestedPermissions?.toSet().orEmpty()
        val forbidden = setOf(
            "android.permission.USE_EXACT_ALARM",
            "android.permission.USE_FULL_SCREEN_INTENT",
            "android.permission.FOREGROUND_SERVICE_SPECIAL_USE",
            "android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS",
            "android.permission.QUERY_ALL_PACKAGES",
        )
        assertTrue(
            "Found disallowed Play permissions: ${declared.intersect(forbidden)}",
            declared.intersect(forbidden).isEmpty(),
        )
        assertTrue(declared.contains("android.permission.SCHEDULE_EXACT_ALARM"))
        assertTrue(declared.contains("android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK"))

        // If release merged manifest exists under build/, audit the real release manifest too.
        val releaseManifest = File("../build/app/intermediates/merged_manifest/release/processReleaseMainManifest/AndroidManifest.xml")
            .takeIf { it.exists() }
            ?: File("build/app/intermediates/merged_manifest/release/processReleaseMainManifest/AndroidManifest.xml")
                .takeIf { it.exists() }
        if (releaseManifest != null) {
            val xml = releaseManifest.readText()
            forbidden.forEach { disallowed ->
                assertFalse("Release merged manifest contains disallowed $disallowed", xml.contains(disallowed))
            }
            assertTrue(xml.contains("""android:allowBackup="false""""))
            assertTrue(xml.contains("""android:usesCleartextTraffic="false""""))
            assertTrue(xml.contains("""android:networkSecurityConfig="@xml/network_security_config""""))
            assertTrue(xml.contains("""android:dataExtractionRules="@xml/data_extraction_rules""""))
        }
    }
}
