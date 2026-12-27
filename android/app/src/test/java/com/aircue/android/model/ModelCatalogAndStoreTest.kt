package com.aircue.android.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class ModelCatalogAndStoreTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class InMemoryAesGcmCipher : SecretCipher {
        private val key: SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        private val rng = SecureRandom()
        var invalidateAll = false

        override fun encrypt(plaintext: ByteArray, aad: ByteArray): EncryptedBlob {
            if (invalidateAll) throw SecretStorageException.KeyInvalidated()
            val iv = ByteArray(12).also { rng.nextBytes(it) }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
            cipher.updateAAD(aad)
            return EncryptedBlob(iv = iv, ciphertext = cipher.doFinal(plaintext))
        }

        override fun decrypt(blob: EncryptedBlob, aad: ByteArray): ByteArray {
            if (invalidateAll) throw SecretStorageException.KeyInvalidated()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, blob.iv))
            cipher.updateAAD(aad)
            return cipher.doFinal(blob.ciphertext)
        }
    }

    @Test
    fun classifiesDeepSeekV4AsVisionAndLegacyAsTextOnly() {
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("deepseek-v4"))
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("deepseek-v4.1-flash"))
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("org/deepseek-v5-pro"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("deepseek-v3"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("deepseek-v2.5"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("deepseek-r1"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("deepseek-chat"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("deepseek-coder"))
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("deepseek-vl2"))
        assertEquals(ModelCapability.REALTIME, ModelCatalog.classify("qwen3.8-omni-flash-realtime"))
        assertEquals(ModelCapability.REALTIME, ModelCatalog.classify("gpt-4o-realtime-preview"))
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("glm-4.5v"))
        assertEquals(ModelCapability.VISION, ModelCatalog.classify("doubao-seed-2.0-pro"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("qwen3-coder-plus"))
        assertEquals(ModelCapability.TEXT_ONLY, ModelCatalog.classify("text-embedding-3-large"))
    }

    @Test
    fun parsesLargeModelCatalogStrictlyViaStrictJson() {
        val entries = (1..120).joinToString(",") { """{"id":"vendor/deepseek-v4-m$it"}""" }
        val json = """{"data":[$entries,{"id":"deepseek-r1"},{"id":"qwen3.8-omni-flash-realtime"}]}"""
        val models = ModelCatalog.parseModels(json)
        assertEquals(122, models.size)
        assertEquals(ModelCapability.REALTIME, models.first().capability)
        assertTrue(models.any { it.id == "vendor/deepseek-v4-m1" && it.capability == ModelCapability.VISION })
        assertTrue(models.any { it.id == "deepseek-r1" && it.capability == ModelCapability.TEXT_ONLY })
    }

    @Test
    fun profileStoreEncryptsKeysWithAadAndHandlesInvalidation() {
        val dir = tempFolder.newFolder("vault")
        val cipher = InMemoryAesGcmCipher()
        val store = ProfileStore(dir, cipher)

        val primaryEp = "https://api.openai.com/v1"
        val secret = "sk-test-super-secret-value-123456"
        val speechSecret = "sk-speech-only-secret-987654"

        store.putKey(secret, primaryEp)
        val rawCreds = File(dir, ProfileStore.CREDENTIALS_FILE_NAME).readText()
        assertFalse("plaintext key must never exist on disk", rawCreds.contains(secret))

        // Speech falls back to primary key when no dedicated slot exists.
        assertEquals(SecretReadResult.Found(secret), store.getSpeechKey(primaryEp))
        store.putSpeechKey(speechSecret, primaryEp)
        assertTrue(store.hasDedicatedSpeechKey(primaryEp))
        assertEquals(SecretReadResult.Found(speechSecret), store.getSpeechKey(primaryEp))
        assertEquals(SecretReadResult.Found(secret), store.getKey(primaryEp))

        // Verify toString() never reveals secret.
        assertFalse(store.getKey(primaryEp).toString().contains(secret))

        // Verify POSIX owner-only perms when supported.
        try {
            val perms = Files.getPosixFilePermissions(File(dir, ProfileStore.CREDENTIALS_FILE_NAME).toPath())
            assertFalse(perms.contains(PosixFilePermission.GROUP_READ))
            assertFalse(perms.contains(PosixFilePermission.OTHERS_READ))
        } catch (_: UnsupportedOperationException) {
            // Non-POSIX FS.
        }

        // Simulate Keystore invalidation -> graceful NeedsReentry without crashing.
        cipher.invalidateAll = true
        val res = store.getKey(primaryEp)
        assertTrue("expected NeedsReentry, got $res", res is SecretReadResult.NeedsReentry)
    }

    @Test
    fun profileStoreImportRejectsSecretsAndHotSwitches() {
        val dir = tempFolder.newFolder("profiles")
        val cipher = InMemoryAesGcmCipher()
        val store = ProfileStore(dir, cipher)

        val p1 = ModelProfile(
            name = "方案A",
            providers = listOf(ProviderPreset(id = "p1", name = "A", baseUrl = "https://api.openai.com/v1", model = "gpt-4o")),
            activeProviderId = "p1"
        )
        store.saveNewOrUpdateProfile(p1, setActive = true)
        val exported = store.exportProfileJson(p1)
        val imported = store.importProfileJson(exported, setActive = false)
        assertTrue(imported.name.startsWith("方案A"))

        val switched = store.switchProfile(imported.name)
        assertEquals(imported.name, switched.name)

        // Embedded secret field must be rejected.
        var rejected = false
        try {
            store.importProfileJson("""{"name":"evil","apiKey":"sk-abc1234567890"}""")
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        assertTrue(rejected)
    }

    @Test
    fun profileStoreHandlesCorruptCredentialsGracefully() {
        val dir = tempFolder.newFolder("corrupt-vault")
        File(dir, ProfileStore.CREDENTIALS_FILE_NAME).writeText("{not-valid-json")
        val store = ProfileStore(dir, InMemoryAesGcmCipher())
        val ep = "https://api.openai.com/v1"
        assertTrue(store.getKey(ep) is SecretReadResult.NeedsReentry)
        assertTrue(store.getSpeechKey(ep) is SecretReadResult.NeedsReentry)

        store.clearAllCorruptCredentials()
        assertEquals(SecretReadResult.NotConfigured, store.getKey(ep))

        // Re-corrupt and verify saving a fresh key cleanly replaces and recovers.
        File(dir, ProfileStore.CREDENTIALS_FILE_NAME).writeText("[1,2,3]")
        val store2 = ProfileStore(dir, InMemoryAesGcmCipher())
        assertTrue(store2.getKey(ep) is SecretReadResult.NeedsReentry)
        store2.putKey("sk-recovered-key-123456", ep)
        assertEquals(SecretReadResult.Found("sk-recovered-key-123456"), store2.getKey(ep))
    }
}
