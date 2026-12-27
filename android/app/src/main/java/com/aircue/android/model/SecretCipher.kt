package com.aircue.android.model

import java.util.Base64

/**
 * Encrypted blob produced by [SecretCipher].
 * Never logs or exposes plaintext or raw ciphertext in [toString].
 */
data class EncryptedBlob(
    val iv: ByteArray,
    val ciphertext: ByteArray,
    val version: Int = CURRENT_VERSION
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EncryptedBlob) return false
        return version == other.version && iv.contentEquals(other.iv) && ciphertext.contentEquals(other.ciphertext)
    }

    override fun hashCode(): Int {
        var result = iv.contentHashCode()
        result = 31 * result + ciphertext.contentHashCode()
        result = 31 * result + version
        return result
    }

    override fun toString(): String = "EncryptedBlob(version=$version, ivBytes=${iv.size}, ciphertextBytes=${ciphertext.size})"

    fun encodeBase64(): String {
        val enc = Base64.getEncoder()
        return "$version:${enc.encodeToString(iv)}:${enc.encodeToString(ciphertext)}"
    }

    companion object {
        const val CURRENT_VERSION: Int = 1

        fun decodeBase64(encoded: String): EncryptedBlob {
            val parts = encoded.split(':')
            if (parts.size != 3) {
                throw SecretStorageException.CorruptData("加密记录格式无效")
            }
            val version = parts[0].toIntOrNull()
                ?: throw SecretStorageException.CorruptData("加密版本无效")
            if (version != CURRENT_VERSION) {
                throw SecretStorageException.CorruptData("不支持的加密版本：$version")
            }
            val dec = Base64.getDecoder()
            val iv = try {
                dec.decode(parts[1])
            } catch (_: IllegalArgumentException) {
                throw SecretStorageException.CorruptData("加密 IV 损坏")
            }
            val ct = try {
                dec.decode(parts[2])
            } catch (_: IllegalArgumentException) {
                throw SecretStorageException.CorruptData("加密密文损坏")
            }
            if (iv.isEmpty() || ct.isEmpty()) {
                throw SecretStorageException.CorruptData("加密数据为空")
            }
            return EncryptedBlob(iv = iv, ciphertext = ct, version = version)
        }
    }
}

sealed class SecretStorageException(message: String, cause: Throwable? = null) : RuntimeException(message, cause) {
    class KeyInvalidated(message: String = "加密密钥已失效，请重新输入 API 密钥。", cause: Throwable? = null) :
        SecretStorageException(message, cause)

    class CorruptData(message: String = "本地加密凭据已损坏，请重新输入 API 密钥。", cause: Throwable? = null) :
        SecretStorageException(message, cause)

    class IoError(message: String = "本地凭据读写失败。", cause: Throwable? = null) :
        SecretStorageException(message, cause)
}

/**
 * Abstract AEAD cipher so [ProfileStore] is 100% pure-JVM testable without Android Keystore.
 * Implementations MUST use authenticated encryption (e.g. AES-256-GCM) with a unique random IV
 * per [encrypt] call and authenticate [aad].
 */
interface SecretCipher {
    fun encrypt(plaintext: ByteArray, aad: ByteArray): EncryptedBlob
    fun decrypt(blob: EncryptedBlob, aad: ByteArray): ByteArray
}
