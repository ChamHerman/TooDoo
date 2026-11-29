package com.chamherman.toodoo

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.ProviderException
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Hardware-backed Android Keystore (AES-256-GCM) credential store for BYOK secrets.
 * Ciphertext blobs are bound to each secret key via GCM AAD and kept isolated in
 * private SharedPreferences — never written to SQLite or exported JSON backups.
 */
class KeystoreSecureStorage(
    context: Context,
    private val keyProvider: () -> SecretKey = { getOrCreateMasterKey() },
    private val usesSystemKeystore: Boolean = true,
) {
    constructor(context: Context, customKeyProvider: () -> SecretKey) : this(
        context = context,
        keyProvider = customKeyProvider,
        usesSystemKeystore = false,
    )

    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    fun writeSecret(key: String, value: String) {
        val cleanKey = requireCleanKey(key)
        val encoded = try {
            encryptValue(cleanKey, value)
        } catch (err: KeyPermanentlyInvalidatedException) {
            if (!usesSystemKeystore) throw GeneralSecurityException("Keystore key invalidated", err)
            resetSystemKeyAndPrefs()
            encryptValue(cleanKey, value)
        } catch (err: InvalidKeyException) {
            if (!usesSystemKeystore) throw GeneralSecurityException("Invalid Keystore key", err)
            resetSystemKeyAndPrefs()
            encryptValue(cleanKey, value)
        }
        if (!prefs.edit().putString(storageKey(cleanKey), encoded).commit()) {
            throw IllegalStateException("Failed to persist encrypted secret")
        }
    }

    @Synchronized
    fun readSecret(key: String): String? {
        val cleanKey = requireCleanKey(key)
        val encoded = prefs.getString(storageKey(cleanKey), null) ?: return null
        val payload = try {
            Base64.decode(encoded, Base64.NO_WRAP)
        } catch (err: IllegalArgumentException) {
            throw GeneralSecurityException("Corrupt encrypted secret encoding", err)
        }
        if (payload.isEmpty()) return null
        val ivLen = payload[0].toInt() and 0xFF
        if (ivLen <= 0 || payload.size <= 1 + ivLen) {
            throw GeneralSecurityException("Corrupt encrypted payload header")
        }
        val iv = payload.copyOfRange(1, 1 + ivLen)
        val ciphertext = payload.copyOfRange(1 + ivLen, payload.size)

        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, keyProvider(), GCMParameterSpec(GCM_TAG_BITS, iv))
            cipher.updateAAD(cleanKey.toByteArray(Charsets.UTF_8))
            String(cipher.doFinal(ciphertext), Charsets.UTF_8)
        } catch (err: AEADBadTagException) {
            throw GeneralSecurityException("Keystore ciphertext verification failed", err)
        } catch (err: KeyPermanentlyInvalidatedException) {
            if (usesSystemKeystore) {
                resetSystemKeyAndPrefs()
                return null
            }
            throw GeneralSecurityException("Keystore key invalidated", err)
        } catch (err: UnrecoverableKeyException) {
            if (usesSystemKeystore) {
                resetSystemKeyAndPrefs()
                return null
            }
            throw GeneralSecurityException("Keystore key unrecoverable", err)
        }
    }

    @Synchronized
    fun deleteSecret(key: String) {
        val cleanKey = requireCleanKey(key)
        if (!prefs.edit().remove(storageKey(cleanKey)).commit()) {
            throw IllegalStateException("Failed to delete secret")
        }
    }

    @Synchronized
    fun deleteAllSecrets() {
        if (!prefs.edit().clear().commit()) {
            throw IllegalStateException("Failed to clear secure storage")
        }
        if (usesSystemKeystore) {
            deleteMasterKeyAlias()
        }
    }

    private fun encryptValue(cleanKey: String, value: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, keyProvider())
        cipher.updateAAD(cleanKey.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val payload = ByteBuffer.allocate(1 + iv.size + ciphertext.size)
            .put(iv.size.toByte())
            .put(iv)
            .put(ciphertext)
            .array()
        return Base64.encodeToString(payload, Base64.NO_WRAP)
    }

    private fun resetSystemKeyAndPrefs() {
        prefs.edit().clear().commit()
        deleteMasterKeyAlias()
    }

    companion object {
        const val PREFS_NAME = "toodoo_secure_storage"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val KEY_ALIAS = "toodoo_byok_master_key"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_TAG_BITS = 128
        private val keyLock = Any()

        fun requireCleanKey(raw: String?): String {
            val clean = raw?.trim().orEmpty()
            if (clean.isEmpty()) {
                throw IllegalArgumentException("secret key required")
            }
            return clean
        }

        private fun storageKey(cleanKey: String): String = "secret_$cleanKey"

        private fun deleteMasterKeyAlias() {
            synchronized(keyLock) {
                try {
                    val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
                    if (keyStore.containsAlias(KEY_ALIAS)) {
                        keyStore.deleteEntry(KEY_ALIAS)
                    }
                } catch (_: GeneralSecurityException) {
                } catch (_: ProviderException) {
                }
            }
        }

        private fun getOrCreateMasterKey(): SecretKey {
            synchronized(keyLock) {
                val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
                val existing = try {
                    keyStore.getKey(KEY_ALIAS, null) as? SecretKey
                } catch (_: UnrecoverableKeyException) {
                    keyStore.deleteEntry(KEY_ALIAS)
                    null
                }
                if (existing != null) {
                    return existing
                }
                val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
                val spec = KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build()
                generator.init(spec)
                return generator.generateKey()
            }
        }
    }
}
