package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.safety.TextSecurity
import java.io.File
import java.io.FileOutputStream
import java.nio.charset.StandardCharsets
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermission
import java.nio.file.attribute.PosixFilePermissions
import java.util.EnumSet
import java.util.UUID

sealed interface SecretReadResult {
    data class Found(val apiKey: String) : SecretReadResult {
        override fun toString(): String = "SecretReadResult.Found(len=${apiKey.length})"
    }

    data object NotConfigured : SecretReadResult

    /** Surface cleanly to UI without crashing or logging ciphertext/keys. */
    data class NeedsReentry(val message: String) : SecretReadResult
}

data class ProfileStoreSnapshot(
    val activeProfile: ModelProfile,
    val otherProfiles: List<ModelProfile>
) {
    val allProfiles: List<ModelProfile> get() = listOf(activeProfile) + otherProfiles
}

/**
 * Local private store for multi-profile model configurations and AES-256-GCM encrypted API keys.
 *
 * Security invariants:
 * - Metadata (`profiles.json`) and credentials (`credentials.enc.json`) are strictly separated.
 * - Every API key is encrypted individually via [SecretCipher] with AAD bound to `"aircue:secret:v1:<slot>"`.
 * - Atomic write via temp file + `fd.sync()` + rename.
 * - Symlinks rejected on both directory and files; POSIX `0700` / `0600` enforced best-effort.
 * - Primary & grounding providers sharing the exact normalized endpoint share one key slot;
 *   only `speech|<normalized_endpoint>` is stored independently.
 * - Zero API keys or ciphertexts ever appear in logs, exceptions, or `toString()`.
 */
class ProfileStore(
    private val directory: File,
    private val cipher: SecretCipher
) {
    private val lock = Any()
    private val profilesFile = File(directory, PROFILES_FILE_NAME)
    private val credentialsFile = File(directory, CREDENTIALS_FILE_NAME)

    private var cachedSnapshot: ProfileStoreSnapshot? = null
    private var cachedEncryptedMap: MutableMap<String, String>? = null
    private var credentialsCorrupt: Boolean = false

    fun loadSnapshot(): ProfileStoreSnapshot = synchronized(lock) {
        cachedSnapshot?.let { return it }
        enforcePermissionsLocked()
        if (!profilesFile.exists() || isSymlink(profilesFile)) {
            val initial = ProfileStoreSnapshot(activeProfile = ModelProfile.blank("默认方案"), otherProfiles = emptyList())
            cachedSnapshot = initial
            return initial
        }
        val raw = try {
            profilesFile.readText(StandardCharsets.UTF_8)
        } catch (_: Exception) {
            val fallback = ProfileStoreSnapshot(activeProfile = ModelProfile.blank("默认方案"), otherProfiles = emptyList())
            cachedSnapshot = fallback
            return fallback
        }
        val parsed = try {
            decodeSnapshot(raw)
        } catch (_: Exception) {
            ProfileStoreSnapshot(activeProfile = ModelProfile.blank("默认方案"), otherProfiles = emptyList())
        }
        cachedSnapshot = parsed
        return parsed
    }

    fun saveActiveProfile(profile: ModelProfile): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        val otherNames = current.otherProfiles.map { it.name }.toSet()
        val validated = profile.validated(existingOtherNames = otherNames, allowIncomplete = true)
        val next = current.copy(activeProfile = validated)
        persistSnapshotLocked(next)
        validated
    }

    /**
     * Updates the active profile in-place (including safe rename).
     * Rejects renaming onto any name in [ProfileStoreSnapshot.otherProfiles] and never leaves
     * a ghost copy of the previous active profile name.
     */
    fun updateActiveProfile(profile: ModelProfile): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        val forbiddenNames = current.otherProfiles.map { it.name }.toSet()
        val validated = profile.validated(existingOtherNames = forbiddenNames, allowIncomplete = false)
        val next = ProfileStoreSnapshot(activeProfile = validated, otherProfiles = current.otherProfiles)
        persistSnapshotLocked(next)
        validated
    }

    /** Zero-side-effect API key format check matching [putKey] / [putSpeechKey] constraints. */
    fun validateKeyFormat(rawKey: String) {
        validateApiKey(rawKey)
    }

    /** Restores a previously captured snapshot on disk and in memory (for transactional rollback). */
    fun restoreSnapshot(snapshot: ProfileStoreSnapshot) = synchronized(lock) {
        persistSnapshotLocked(snapshot)
    }

    fun saveNewOrUpdateProfile(profile: ModelProfile, setActive: Boolean = true): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        val existingOthers = current.otherProfiles.filter { it.name != profile.profileTitle }
        val forbiddenNames = if (setActive) {
            existingOthers.map { it.name }.toSet()
        } else {
            (existingOthers.map { it.name } + current.activeProfile.name).toSet()
        }
        val validated = profile.validated(existingOtherNames = forbiddenNames, allowIncomplete = false)
        val next = if (setActive) {
            val archived = current.otherProfiles.filter { it.name != validated.name }.toMutableList()
            if (hasSettings(current.activeProfile) && current.activeProfile.name != validated.name) {
                archived.add(current.activeProfile)
            }
            ProfileStoreSnapshot(activeProfile = validated, otherProfiles = archived)
        } else {
            current.copy(otherProfiles = existingOthers + validated)
        }
        persistSnapshotLocked(next)
        validated
    }

    fun createBlankProfile(): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        val existingNames = current.allProfiles.map { it.name }.toSet()
        var n = 1
        var candidate = "新方案 $n"
        while (candidate in existingNames) {
            n++
            candidate = "新方案 $n"
        }
        val blank = ModelProfile.blank(candidate)
        val others = current.otherProfiles.toMutableList()
        if (hasSettings(current.activeProfile)) {
            others.add(current.activeProfile)
        }
        val next = ProfileStoreSnapshot(activeProfile = blank, otherProfiles = others)
        persistSnapshotLocked(next)
        blank
    }

    fun duplicateActiveProfile(): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        val allNames = current.allProfiles.map { it.name }.toSet()
        val copy = current.activeProfile.duplicate(allNames)
        val others = current.otherProfiles.toMutableList()
        if (hasSettings(current.activeProfile)) {
            others.add(current.activeProfile)
        }
        val next = ProfileStoreSnapshot(activeProfile = copy, otherProfiles = others)
        persistSnapshotLocked(next)
        copy
    }

    fun switchProfile(name: String): ModelProfile = synchronized(lock) {
        val current = loadSnapshot()
        if (current.activeProfile.name == name) return current.activeProfile
        val idx = current.otherProfiles.indexOfFirst { it.name == name }
        require(idx >= 0) { "找不到这个方案。" }
        val nextOthers = current.otherProfiles.toMutableList()
        val target = nextOthers.removeAt(idx)
        if (hasSettings(current.activeProfile)) {
            nextOthers.add(current.activeProfile)
        }
        val validatedTarget = target.validated(existingOtherNames = nextOthers.map { it.name }.toSet(), allowIncomplete = true)
        persistSnapshotLocked(ProfileStoreSnapshot(activeProfile = validatedTarget, otherProfiles = nextOthers))
        validatedTarget
    }

    fun deleteProfile(name: String): ProfileStoreSnapshot = synchronized(lock) {
        val current = loadSnapshot()
        val next = if (current.activeProfile.name == name) {
            if (current.otherProfiles.isEmpty()) {
                ProfileStoreSnapshot(activeProfile = ModelProfile.blank("默认方案"), otherProfiles = emptyList())
            } else {
                val nextOthers = current.otherProfiles.toMutableList()
                val replacement = nextOthers.removeAt(0)
                ProfileStoreSnapshot(activeProfile = replacement, otherProfiles = nextOthers)
            }
        } else {
            current.copy(otherProfiles = current.otherProfiles.filterNot { it.name == name })
        }
        persistSnapshotLocked(next)
        next
    }

    /**
     * Imports a profile JSON snapshot while strictly stripping any embedded secret-like fields
     * and forcing `allowRealtimeScreen = false` until the user explicitly re-grants consent.
     */
    fun importProfileJson(rawJson: String, setActive: Boolean = false): ModelProfile = synchronized(lock) {
        val res = StrictJson.parse(rawJson, maxBytes = 128_000, maxDepth = 16, maxArrayElements = 64)
        val obj = when (res) {
            is StrictJsonResult.Success -> res.value.asObjOrNull()
                ?: throw IllegalArgumentException("导入的方案 JSON 必须是对象。")
            is StrictJsonResult.Failure -> throw IllegalArgumentException("导入方案格式无效：${res.error}")
        }
        // Reject any accidental API key embedded anywhere in the imported profile JSON.
        rejectEmbeddedSecrets(obj)
        val decoded = decodeProfile(obj).copy(allowRealtimeScreen = false)
        val current = loadSnapshot()
        val existingNames = current.allProfiles.map { it.name }.toSet()
        val uniqueName = if (decoded.profileTitle in existingNames) {
            val base = TextSecurity.truncateCodePoints(decoded.profileTitle, 32) + " 导入"
            var candidate = base
            var i = 1
            while (candidate in existingNames) {
                i++
                candidate = "$base $i"
            }
            candidate
        } else {
            decoded.profileTitle
        }
        val prepared = decoded.copy(
            name = uniqueName,
            allowRealtimeScreen = if (decoded.usesRealtimeVoiceSession) false else null
        )
        saveNewOrUpdateProfile(prepared, setActive = setActive)
    }

    /** Exports a profile with zero secrets and `allowRealtimeScreen` stripped. */
    fun exportProfileJson(profile: ModelProfile): String =
        StrictJson.stringify(encodeProfile(profile.copy(allowRealtimeScreen = null)), sortObjectKeys = true)

    private class CorruptBackupMap : LinkedHashMap<String, String>()

    fun isCredentialsCorrupt(): Boolean = synchronized(lock) {
        loadEncryptedMapLocked()
        credentialsCorrupt
    }

    /** Returns a snapshot copy of Base64-encoded encrypted credential slots, or `null` when corrupt. */
    fun snapshotEncryptedCredentialsOrNull(): Map<String, String>? = synchronized(lock) {
        val map = loadEncryptedMapLocked()
        if (credentialsCorrupt) null else LinkedHashMap(map)
    }

    /** Returns a snapshot copy of Base64-encoded encrypted credential slots (zero plaintext exposure). */
    fun snapshotEncryptedCredentials(): Map<String, String> = synchronized(lock) {
        val map = loadEncryptedMapLocked()
        if (credentialsCorrupt) CorruptBackupMap() else LinkedHashMap(map)
    }

    /** Restores previously captured encrypted credential slots when non-null. */
    fun restoreEncryptedCredentialsIfNotNull(backup: Map<String, String>?) {
        if (backup == null) return
        restoreEncryptedCredentials(backup)
    }

    /** Restores previously captured Base64-encoded encrypted credential slots on disk and in memory. */
    fun restoreEncryptedCredentials(backup: Map<String, String>) = synchronized(lock) {
        // Never overwrite a corrupt credentials.enc.json file with an empty rollback snapshot.
        if (backup is CorruptBackupMap || (credentialsCorrupt && backup.isEmpty())) return
        persistEncryptedMapLocked(LinkedHashMap(backup))
    }

    fun putKey(apiKey: String, endpoint: String) = synchronized(lock) {
        val clean = validateApiKey(apiKey)
        val normalized = EndpointValidator.normalize(endpoint)
        val nextMap = LinkedHashMap(loadEncryptedMapLocked())
        val plain = clean.toByteArray(StandardCharsets.UTF_8)
        val encrypted = try {
            cipher.encrypt(plain, aadFor(normalized))
        } finally {
            plain.fill(0)
        }
        nextMap[normalized] = encrypted.encodeBase64()
        persistEncryptedMapLocked(nextMap)
    }

    fun clearKey(endpoint: String) = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull() ?: return
        val nextMap = LinkedHashMap(loadEncryptedMapLocked())
        var changed = false
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            if (nextMap.remove(k) != null) changed = true
        }
        if (changed) persistEncryptedMapLocked(nextMap)
    }

    fun getKey(endpoint: String): SecretReadResult = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull()
            ?: return SecretReadResult.NotConfigured
        val map = loadEncryptedMapLocked()
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            val encoded = map[k] ?: continue
            return decryptSlot(encoded, k)
        }
        if (credentialsCorrupt) {
            return SecretReadResult.NeedsReentry("本地加密凭据文件已损坏，请重新输入 API 密钥。")
        }
        return SecretReadResult.NotConfigured
    }

    fun hasSavedKey(endpoint: String): Boolean = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull() ?: return false
        val map = loadEncryptedMapLocked()
        return EndpointValidator.candidateVaultKeys(normalized).any { !map[it].isNullOrEmpty() }
    }

    fun isConfigured(endpoint: String): Boolean {
        if (endpoint.isBlank()) return false
        return EndpointValidator.isLocalEndpoint(endpoint) || hasSavedKey(endpoint)
    }

    fun putSpeechKey(apiKey: String, endpoint: String) = synchronized(lock) {
        val clean = validateApiKey(apiKey)
        val normalized = EndpointValidator.normalize(endpoint)
        val slot = speechSlot(normalized)
        val nextMap = LinkedHashMap(loadEncryptedMapLocked())
        val plain = clean.toByteArray(StandardCharsets.UTF_8)
        val encrypted = try {
            cipher.encrypt(plain, aadFor(slot))
        } finally {
            plain.fill(0)
        }
        nextMap[slot] = encrypted.encodeBase64()
        persistEncryptedMapLocked(nextMap)
    }

    fun clearSpeechKey(endpoint: String) = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull() ?: return
        val nextMap = LinkedHashMap(loadEncryptedMapLocked())
        var changed = false
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            if (nextMap.remove(speechSlot(k)) != null) changed = true
        }
        if (changed) persistEncryptedMapLocked(nextMap)
    }

    fun hasDedicatedSpeechKey(endpoint: String): Boolean = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull() ?: return false
        val map = loadEncryptedMapLocked()
        return EndpointValidator.candidateVaultKeys(normalized).any { !map[speechSlot(it)].isNullOrEmpty() }
    }

    /** Strictly reads only the dedicated speech key slot for [endpoint]; never falls back to the primary key slot. */
    fun getSpeechKeyExact(endpoint: String): SecretReadResult = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull()
            ?: return SecretReadResult.NotConfigured
        val map = loadEncryptedMapLocked()
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            val slot = speechSlot(k)
            val encoded = map[slot] ?: continue
            return decryptSlot(encoded, slot)
        }
        if (credentialsCorrupt) {
            return SecretReadResult.NeedsReentry("本地加密凭据文件已损坏，请重新输入 API 密钥。")
        }
        return SecretReadResult.NotConfigured
    }

    fun getSpeechKey(endpoint: String): SecretReadResult = synchronized(lock) {
        val normalized = runCatching { EndpointValidator.normalize(endpoint) }.getOrNull()
            ?: return SecretReadResult.NotConfigured
        val map = loadEncryptedMapLocked()
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            val slot = speechSlot(k)
            val encoded = map[slot] ?: continue
            return decryptSlot(encoded, slot)
        }
        for (k in EndpointValidator.candidateVaultKeys(normalized)) {
            val encoded = map[k] ?: continue
            return decryptSlot(encoded, k)
        }
        if (credentialsCorrupt) {
            return SecretReadResult.NeedsReentry("本地加密凭据文件已损坏，请重新输入 API 密钥。")
        }
        return SecretReadResult.NotConfigured
    }

    fun clearAllCorruptCredentials() = synchronized(lock) {
        cachedEncryptedMap = mutableMapOf()
        credentialsCorrupt = false
        if (!isSymlink(credentialsFile) && credentialsFile.exists()) {
            credentialsFile.delete()
        }
    }

    override fun toString(): String = "ProfileStore(dir=${directory.name})"

    private fun decryptSlot(encoded: String, slot: String): SecretReadResult {
        return try {
            val blob = EncryptedBlob.decodeBase64(encoded)
            val plain = cipher.decrypt(blob, aadFor(slot))
            try {
                val key = String(plain, StandardCharsets.UTF_8).trim()
                if (key.isEmpty()) SecretReadResult.NeedsReentry("本地密钥为空，请重新输入 API 密钥。")
                else SecretReadResult.Found(key)
            } finally {
                plain.fill(0)
            }
        } catch (e: SecretStorageException.KeyInvalidated) {
            SecretReadResult.NeedsReentry(e.message ?: "加密密钥已失效，请重新输入 API 密钥。")
        } catch (e: SecretStorageException.CorruptData) {
            SecretReadResult.NeedsReentry(e.message ?: "本地加密凭据已损坏，请重新输入 API 密钥。")
        } catch (_: Exception) {
            SecretReadResult.NeedsReentry("本地凭据解密失败，请重新输入 API 密钥。")
        }
    }

    private fun validateApiKey(raw: String): String {
        val clean = raw.trim()
        require(clean.isNotEmpty()) { "密钥不能为空。" }
        require(clean.toByteArray(StandardCharsets.UTF_8).size <= MAX_KEY_BYTES) { "密钥过长。" }
        require(clean.none { it.isWhitespace() || it.code < 0x20 || it.code == 0x7F }) { "密钥不能包含空白或控制字符。" }
        return clean
    }

    private fun speechSlot(normalizedEndpoint: String): String = "speech|$normalizedEndpoint"

    private fun aadFor(slot: String): ByteArray = "aircue:secret:v1:$slot".toByteArray(StandardCharsets.UTF_8)

    private fun hasSettings(profile: ModelProfile): Boolean =
        profile.model.isNotBlank() ||
            profile.activeEndpoint.isNotBlank() ||
            profile.customSpeechModel.isNotBlank() ||
            profile.customSpeechEndpoint.isNotBlank() ||
            profile.providers.size > 1

    private fun loadEncryptedMapLocked(): MutableMap<String, String> {
        cachedEncryptedMap?.let { return it }
        enforcePermissionsLocked()
        if (!credentialsFile.exists()) {
            val empty = mutableMapOf<String, String>()
            cachedEncryptedMap = empty
            credentialsCorrupt = false
            return empty
        }
        if (isSymlink(credentialsFile)) {
            val empty = mutableMapOf<String, String>()
            cachedEncryptedMap = empty
            credentialsCorrupt = true
            return empty
        }
        val raw = try {
            credentialsFile.readText(StandardCharsets.UTF_8)
        } catch (_: Exception) {
            val empty = mutableMapOf<String, String>()
            cachedEncryptedMap = empty
            credentialsCorrupt = true
            return empty
        }
        val map = mutableMapOf<String, String>()
        var corrupt = false
        when (val res = StrictJson.parse(raw, maxBytes = 256_000, maxDepth = 4, maxArrayElements = 256)) {
            is StrictJsonResult.Success -> {
                val obj = res.value.asObjOrNull()
                if (obj != null) {
                    for ((k, v) in obj.fields) {
                        v.asStringOrNull()?.let { map[k] = it }
                    }
                } else {
                    corrupt = true
                }
            }
            is StrictJsonResult.Failure -> {
                // Corrupt file; surface NeedsReentry via credentialsCorrupt without crashing.
                corrupt = true
            }
        }
        cachedEncryptedMap = map
        credentialsCorrupt = corrupt
        return map
    }

    private fun persistSnapshotLocked(snapshot: ProfileStoreSnapshot) {
        val json = StrictJson.stringify(encodeSnapshot(snapshot), sortObjectKeys = true)
        writeAtomic(profilesFile, json.toByteArray(StandardCharsets.UTF_8))
        cachedSnapshot = snapshot
    }

    private fun persistEncryptedMapLocked(map: MutableMap<String, String>) {
        val obj = JsonValue.Obj(LinkedHashMap<String, JsonValue>().apply {
            for ((k, v) in map.toSortedMap()) {
                put(k, JsonValue.Str(v))
            }
        })
        val json = StrictJson.stringify(obj, sortObjectKeys = true)
        writeAtomic(credentialsFile, json.toByteArray(StandardCharsets.UTF_8))
        cachedEncryptedMap = map
        credentialsCorrupt = false
    }

    private fun writeAtomic(target: File, bytes: ByteArray) {
        if (isSymlink(directory)) {
            throw SecretStorageException.IoError("拒绝写入符号链接目录。")
        }
        if (!directory.exists()) {
            try {
                Files.createDirectories(directory.toPath(), PosixFilePermissions.asFileAttribute(OWNER_DIR_PERMS))
            } catch (_: UnsupportedOperationException) {
                if (!directory.mkdirs() && !directory.exists()) {
                    throw SecretStorageException.IoError("无法创建本地配置目录。")
                }
            }
        }
        setPosixPermissionsSafe(directory.toPath(), OWNER_DIR_PERMS)
        if (isSymlink(target)) {
            throw SecretStorageException.IoError("拒绝写入符号链接文件。")
        }
        val tmp = File(directory, ".${target.name}.${UUID.randomUUID()}.tmp")
        try {
            // Born 0600 atomically to eliminate the umask TOCTOU window.
            try {
                Files.createFile(tmp.toPath(), PosixFilePermissions.asFileAttribute(OWNER_FILE_PERMS))
            } catch (_: UnsupportedOperationException) {
                Files.createFile(tmp.toPath())
                setPosixPermissionsSafe(tmp.toPath(), OWNER_FILE_PERMS)
            }
            FileOutputStream(tmp).use { out ->
                out.write(bytes)
                out.fd.sync()
            }
            setPosixPermissionsSafe(tmp.toPath(), OWNER_FILE_PERMS)
            try {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE
                )
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
            setPosixPermissionsSafe(target.toPath(), OWNER_FILE_PERMS)
        } catch (e: SecretStorageException) {
            tmp.delete()
            throw e
        } catch (e: Exception) {
            tmp.delete()
            throw SecretStorageException.IoError("无法保存本地配置文件。", e)
        }
    }

    private fun enforcePermissionsLocked() {
        if (directory.exists() && !isSymlink(directory)) {
            setPosixPermissionsSafe(directory.toPath(), OWNER_DIR_PERMS)
        }
        if (profilesFile.exists() && !isSymlink(profilesFile)) {
            setPosixPermissionsSafe(profilesFile.toPath(), OWNER_FILE_PERMS)
        }
        if (credentialsFile.exists() && !isSymlink(credentialsFile)) {
            setPosixPermissionsSafe(credentialsFile.toPath(), OWNER_FILE_PERMS)
        }
    }

    private fun isSymlink(file: File): Boolean =
        runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)

    private fun setPosixPermissionsSafe(path: Path, perms: Set<PosixFilePermission>) {
        runCatching {
            if (!Files.isSymbolicLink(path) && Files.exists(path, LinkOption.NOFOLLOW_LINKS)) {
                Files.setPosixFilePermissions(path, perms)
            }
        }
    }

    private fun rejectEmbeddedSecrets(value: JsonValue) {
        when (value) {
            is JsonValue.Obj -> {
                for ((k, v) in value.fields) {
                    val lk = k.lowercase()
                    if (lk in FORBIDDEN_IMPORT_KEYS) {
                        throw IllegalArgumentException("导入文件包含密钥字段（$k），已拒绝。")
                    }
                    rejectEmbeddedSecrets(v)
                }
            }
            is JsonValue.Arr -> value.items.forEach(::rejectEmbeddedSecrets)
            is JsonValue.Str -> {
                if (TextSecurity.containsSecret(value.value)) {
                    throw IllegalArgumentException("导入文件包含疑似密钥内容，已拒绝。")
                }
            }
            else -> Unit
        }
    }

    private fun encodeSnapshot(snapshot: ProfileStoreSnapshot): JsonValue.Obj = StrictJson.objOf(
        "version" to JsonValue.NumInt(1L),
        "activeProfile" to encodeProfile(snapshot.activeProfile),
        "otherProfiles" to JsonValue.Arr(snapshot.otherProfiles.map(::encodeProfile))
    )

    private fun decodeSnapshot(raw: String): ProfileStoreSnapshot {
        val res = StrictJson.parse(raw, maxBytes = 512_000, maxDepth = 16, maxArrayElements = 128)
        val obj = (res as? StrictJsonResult.Success)?.value?.asObjOrNull()
            ?: return ProfileStoreSnapshot(ModelProfile.blank("默认方案"), emptyList())
        val active = obj["activeProfile"]?.asObjOrNull()?.let(::decodeProfile) ?: ModelProfile.blank("默认方案")
        val others = obj["otherProfiles"]?.asArrOrNull()?.items?.mapNotNull { it.asObjOrNull()?.let(::decodeProfile) }
            ?: emptyList()
        return ProfileStoreSnapshot(activeProfile = active, otherProfiles = others)
    }

    private fun encodeProfile(p: ModelProfile): JsonValue.Obj {
        val map = LinkedHashMap<String, JsonValue>()
        map["name"] = JsonValue.Str(p.name)
        map["providers"] = JsonValue.Arr(p.providers.map(::encodePreset))
        map["activeProviderId"] = JsonValue.Str(p.activeProviderId)
        map["recognition"] = JsonValue.Str(p.recognition.wireName)
        map["useRealtimeVoiceChannel"] = JsonValue.Bool(p.useRealtimeVoiceChannel)
        map["allowRealtimeScreen"] = p.allowRealtimeScreen?.let { JsonValue.Bool(it) } ?: JsonValue.Null
        map["realtimeVoiceTransport"] = JsonValue.Str(p.realtimeVoiceTransport.wireName)
        map["speechModel"] = JsonValue.Str(p.speechModel)
        map["customSpeechProtocol"] = JsonValue.Str(p.customSpeechProtocol.wireName)
        map["customSpeechEndpoint"] = JsonValue.Str(p.customSpeechEndpoint)
        map["customSpeechModel"] = JsonValue.Str(p.customSpeechModel)
        map["customSpeechRealtimeUrl"] = JsonValue.Str(p.customSpeechRealtimeUrl)
        map["customTranscriptionModel"] = JsonValue.Str(p.customTranscriptionModel)
        map["pace"] = JsonValue.Str(p.pace.wireName)
        map["dualBrainEnabled"] = JsonValue.Bool(p.dualBrainEnabled)
        map["directorProviderId"] = p.directorProviderId?.let { JsonValue.Str(it) } ?: JsonValue.Null
        map["directorModel"] = JsonValue.Str(p.directorModel)
        map["directorThinking"] = JsonValue.Str(p.directorThinking.wireName)
        map["speakWhileExecuting"] = JsonValue.Bool(p.speakWhileExecuting)
        map["longTermMemoryEnabled"] = JsonValue.Bool(p.longTermMemoryEnabled)
        return JsonValue.Obj(map)
    }

    private fun decodeProfile(obj: JsonValue.Obj): ModelProfile {
        val providers = obj["providers"]?.asArrOrNull()?.items
            ?.mapNotNull { it.asObjOrNull()?.let(::decodePreset) }
            ?.takeIf { it.isNotEmpty() }
            ?: ProviderPreset.defaults()
        return ModelProfile(
            name = obj["name"]?.asStringOrNull().orEmpty(),
            providers = providers,
            activeProviderId = obj["activeProviderId"]?.asStringOrNull() ?: providers.first().id,
            recognition = SpeechSource.fromWireName(obj["recognition"]?.asStringOrNull()),
            useRealtimeVoiceChannel = obj["useRealtimeVoiceChannel"]?.asBoolOrNull() ?: false,
            allowRealtimeScreen = obj["allowRealtimeScreen"]?.asBoolOrNull(),
            realtimeVoiceTransport = RealtimeVoiceTransport.fromWireName(obj["realtimeVoiceTransport"]?.asStringOrNull()),
            speechModel = obj["speechModel"]?.asStringOrNull().orEmpty(),
            customSpeechProtocol = CustomSpeechProtocol.fromWireName(obj["customSpeechProtocol"]?.asStringOrNull()),
            customSpeechEndpoint = obj["customSpeechEndpoint"]?.asStringOrNull().orEmpty(),
            customSpeechModel = obj["customSpeechModel"]?.asStringOrNull().orEmpty(),
            customSpeechRealtimeUrl = obj["customSpeechRealtimeUrl"]?.asStringOrNull().orEmpty(),
            customTranscriptionModel = obj["customTranscriptionModel"]?.asStringOrNull().orEmpty(),
            pace = Pace.fromWireName(obj["pace"]?.asStringOrNull()),
            dualBrainEnabled = obj["dualBrainEnabled"]?.asBoolOrNull() ?: false,
            directorProviderId = obj["directorProviderId"]?.asStringOrNull(),
            directorModel = obj["directorModel"]?.asStringOrNull().orEmpty(),
            directorThinking = ThinkingMode.fromWireName(obj["directorThinking"]?.asStringOrNull()),
            speakWhileExecuting = obj["speakWhileExecuting"]?.asBoolOrNull() ?: false,
            longTermMemoryEnabled = obj["longTermMemoryEnabled"]?.asBoolOrNull() ?: true
        )
    }

    private fun encodePreset(p: ProviderPreset): JsonValue.Obj {
        val map = LinkedHashMap<String, JsonValue>()
        map["id"] = JsonValue.Str(p.id)
        map["name"] = JsonValue.Str(p.name)
        map["baseUrl"] = JsonValue.Str(p.baseUrl)
        map["apiProtocol"] = JsonValue.Str(p.apiProtocol.wireName)
        map["model"] = JsonValue.Str(p.model)
        map["fallbackModel"] = JsonValue.Str(p.fallbackModel)
        map["useToolCalls"] = JsonValue.Bool(p.useToolCalls)
        map["thinking"] = JsonValue.Str(p.thinking.wireName)
        map["builtIn"] = JsonValue.Bool(p.builtIn)
        map["realtimeUrlOverride"] = p.realtimeUrlOverride?.let { JsonValue.Str(it) } ?: JsonValue.Null
        map["visionWebSocketUrl"] = p.visionWebSocketUrl?.let { JsonValue.Str(it) } ?: JsonValue.Null
        map["groundingProviderId"] = p.groundingProviderId?.let { JsonValue.Str(it) } ?: JsonValue.Null
        map["authMode"] = JsonValue.Str(p.authMode.wireName)
        map["capabilities"] = StrictJson.objOf(
            "supportsToolCalls" to JsonValue.Bool(p.capabilities.supportsToolCalls),
            "forcedToolChoiceSupported" to JsonValue.Bool(p.capabilities.forcedToolChoiceSupported),
            "supportsThinking" to JsonValue.Bool(p.capabilities.supportsThinking),
            "thinkingParameterStyle" to JsonValue.Str(p.capabilities.thinkingParameterStyle.wireName),
            "supportsVision" to JsonValue.Bool(p.capabilities.supportsVision),
            "supportsTextActionDsl" to JsonValue.Bool(p.capabilities.supportsTextActionDsl),
            "audioOutputSupported" to JsonValue.Bool(p.capabilities.audioOutputSupported),
            "fixedTemperature" to (p.capabilities.fixedTemperature?.let { JsonValue.NumDouble(it) } ?: JsonValue.Null),
            "supportsThinkingDisable" to JsonValue.Bool(p.capabilities.supportsThinkingDisable),
            "coordinateMode" to JsonValue.Str(p.capabilities.coordinateMode.name),
            "coordinateModeOverridden" to JsonValue.Bool(p.capabilities.coordinateModeOverridden)
        )
        return JsonValue.Obj(map)
    }

    private fun decodePreset(obj: JsonValue.Obj): ProviderPreset {
        val id = obj["id"]?.asStringOrNull().orEmpty().ifEmpty { UUID.randomUUID().toString() }
        val baseUrl = obj["baseUrl"]?.asStringOrNull().orEmpty()
        val model = obj["model"]?.asStringOrNull().orEmpty()
        val capsObj = obj["capabilities"]?.asObjOrNull()
        val hasExplicitOverrideFlag = capsObj?.get("coordinateModeOverridden")?.asBoolOrNull() != null
        val coordOverriddenFlag = capsObj?.get("coordinateModeOverridden")?.asBoolOrNull() ?: false
        val coordRaw = capsObj?.get("coordinateMode")?.asStringOrNull()
        val storedCoord = CoordinateMode.entries.firstOrNull { it.name == coordRaw }
        val inferredCoord = ProviderCapabilities.inferredCoordinateMode(model)
        val coordMode = when {
            coordOverriddenFlag && storedCoord != null -> storedCoord
            !hasExplicitOverrideFlag && storedCoord == CoordinateMode.IMAGE_PIXELS -> CoordinateMode.IMAGE_PIXELS
            else -> inferredCoord
        }
        val effectiveOverridden = coordOverriddenFlag ||
            (!hasExplicitOverrideFlag && storedCoord == CoordinateMode.IMAGE_PIXELS && inferredCoord != CoordinateMode.IMAGE_PIXELS)
        val defaultCaps = ProviderCapabilities.defaults(id = id, baseUrl = baseUrl, model = model)
        val caps = if (capsObj == null) {
            defaultCaps.copy(coordinateMode = coordMode, coordinateModeOverridden = effectiveOverridden)
        } else {
            ProviderCapabilities(
                supportsToolCalls = capsObj["supportsToolCalls"]?.asBoolOrNull() ?: defaultCaps.supportsToolCalls,
                forcedToolChoiceSupported = capsObj["forcedToolChoiceSupported"]?.asBoolOrNull() ?: defaultCaps.forcedToolChoiceSupported,
                supportsThinking = capsObj["supportsThinking"]?.asBoolOrNull() ?: defaultCaps.supportsThinking,
                thinkingParameterStyle = ThinkingStyle.fromWireName(capsObj["thinkingParameterStyle"]?.asStringOrNull()),
                supportsVision = capsObj["supportsVision"]?.asBoolOrNull() ?: defaultCaps.supportsVision,
                supportsTextActionDsl = capsObj["supportsTextActionDsl"]?.asBoolOrNull() ?: defaultCaps.supportsTextActionDsl,
                audioOutputSupported = capsObj["audioOutputSupported"]?.asBoolOrNull() ?: defaultCaps.audioOutputSupported,
                fixedTemperature = when {
                    !capsObj.fields.containsKey("fixedTemperature") -> defaultCaps.fixedTemperature
                    capsObj["fixedTemperature"] is JsonValue.Null -> null
                    else -> capsObj["fixedTemperature"]?.asDoubleOrNull() ?: defaultCaps.fixedTemperature
                },
                supportsThinkingDisable = capsObj["supportsThinkingDisable"]?.asBoolOrNull() ?: defaultCaps.supportsThinkingDisable,
                coordinateMode = coordMode,
                coordinateModeOverridden = effectiveOverridden
            )
        }
        return ProviderPreset(
            id = id,
            name = obj["name"]?.asStringOrNull().orEmpty().ifEmpty { "自定义模型接口" },
            baseUrl = baseUrl,
            apiProtocol = ApiProtocol.fromWireName(obj["apiProtocol"]?.asStringOrNull()),
            model = model,
            fallbackModel = obj["fallbackModel"]?.asStringOrNull().orEmpty(),
            useToolCalls = obj["useToolCalls"]?.asBoolOrNull() ?: true,
            thinking = ThinkingMode.fromWireName(obj["thinking"]?.asStringOrNull()),
            builtIn = obj["builtIn"]?.asBoolOrNull() ?: false,
            realtimeUrlOverride = obj["realtimeUrlOverride"]?.asStringOrNull(),
            visionWebSocketUrl = obj["visionWebSocketUrl"]?.asStringOrNull(),
            groundingProviderId = obj["groundingProviderId"]?.asStringOrNull(),
            capabilities = caps,
            authMode = ProviderAuthMode.fromWireName(obj["authMode"]?.asStringOrNull())
        )
    }

    companion object {
        const val PROFILES_FILE_NAME = "profiles.json"
        const val CREDENTIALS_FILE_NAME = "credentials.enc.json"
        private const val MAX_KEY_BYTES = 4096

        private val FORBIDDEN_IMPORT_KEYS = setOf(
            "apikey", "api_key", "api-key", "token", "access_token", "secret", "authorization", "password"
        )

        private val OWNER_DIR_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE,
            PosixFilePermission.OWNER_EXECUTE
        )
        private val OWNER_FILE_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE
        )
    }
}
