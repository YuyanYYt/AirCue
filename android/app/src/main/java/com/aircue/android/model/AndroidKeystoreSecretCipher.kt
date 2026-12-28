package com.aircue.android.model

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Android Keystore backed AES-256-GCM cipher.
 * Replaces deprecated `androidx.security.crypto.EncryptedSharedPreferences`.
 */
class AndroidKeystoreSecretCipher(
    private val keyAlias: String = DEFAULT_KEY_ALIAS
) : SecretCipher {

    override fun encrypt(plaintext: ByteArray, aad: ByteArray): EncryptedBlob {
        val key = getOrCreateKey()
        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, key)
            if (aad.isNotEmpty()) {
                cipher.updateAAD(aad)
            }
            val iv = cipher.iv
            if (iv == null || iv.size != GCM_IV_BYTES) {
                throw SecretStorageException.IoError("Keystore 生成的 IV 长度异常")
            }
            val ciphertext = cipher.doFinal(plaintext)
            EncryptedBlob(iv = iv, ciphertext = ciphertext)
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw SecretStorageException.KeyInvalidated(cause = e)
        } catch (e: GeneralSecurityException) {
            throw SecretStorageException.IoError("凭据加密失败", e)
        } catch (e: RuntimeException) {
            throw SecretStorageException.IoError("本地加密服务异常", e)
        }
    }

    override fun decrypt(blob: EncryptedBlob, aad: ByteArray): ByteArray {
        if (blob.version != EncryptedBlob.CURRENT_VERSION || blob.iv.size != GCM_IV_BYTES || blob.ciphertext.size < GCM_TAG_BYTES) {
            throw SecretStorageException.CorruptData()
        }
        val key = loadExistingKey() ?: throw SecretStorageException.KeyInvalidated("本地加密密钥不存在，请重新输入 API 密钥。")
        return try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, blob.iv))
            if (aad.isNotEmpty()) {
                cipher.updateAAD(aad)
            }
            cipher.doFinal(blob.ciphertext)
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw SecretStorageException.KeyInvalidated(cause = e)
        } catch (e: AEADBadTagException) {
            throw SecretStorageException.CorruptData("本地凭据校验失败，可能已损坏或密钥已变更。", e)
        } catch (e: GeneralSecurityException) {
            throw SecretStorageException.CorruptData("本地凭据解密失败，请重新输入 API 密钥。", e)
        } catch (e: RuntimeException) {
            throw SecretStorageException.IoError("本地解密服务异常", e)
        }
    }

    /**
     * Rotates the Keystore key (used only after explicit user re-entry following invalidation).
     */
    @Synchronized
    fun resetKey() {
        try {
            val ks = loadKeyStore()
            if (ks.containsAlias(keyAlias)) {
                ks.deleteEntry(keyAlias)
            }
        } catch (_: Exception) {
            // Best-effort cleanup; next encrypt will create a fresh key or surface IoError.
        }
    }

    @Synchronized
    private fun loadExistingKey(): SecretKey? {
        return try {
            val ks = loadKeyStore()
            ks.getKey(keyAlias, null) as? SecretKey
        } catch (e: KeyPermanentlyInvalidatedException) {
            throw SecretStorageException.KeyInvalidated(cause = e)
        } catch (e: GeneralSecurityException) {
            throw SecretStorageException.IoError("无法读取本地加密密钥", e)
        } catch (e: RuntimeException) {
            throw SecretStorageException.IoError("本地加密密钥库异常", e)
        }
    }

    @Synchronized
    private fun getOrCreateKey(): SecretKey {
        loadExistingKey()?.let { return it }
        return try {
            val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
            val spec = KeyGenParameterSpec.Builder(
                keyAlias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(KEY_SIZE_BITS)
                .setRandomizedEncryptionRequired(true)
                .build()
            generator.init(spec)
            generator.generateKey()
        } catch (e: GeneralSecurityException) {
            throw SecretStorageException.IoError("无法创建本地加密密钥", e)
        } catch (e: RuntimeException) {
            throw SecretStorageException.IoError("本地加密密钥库创建异常", e)
        }
    }

    private fun loadKeyStore(): KeyStore {
        return try {
            KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        } catch (e: Exception) {
            throw SecretStorageException.IoError("无法打开 Android Keystore", e)
        }
    }

    companion object {
        const val DEFAULT_KEY_ALIAS = "aircue_profile_secrets_v1"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val KEY_SIZE_BITS = 256
        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val GCM_TAG_BYTES = 16
    }
}
