package com.aircue.android.service

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import java.security.MessageDigest

/**
 * Controlled Level-3 clipboard paste helper enforcing RFC-v2 privacy invariants:
 * 1. Inspects existing clipboard sensitivity metadata BEFORE reading/overwriting.
 *    If the user's current clip is marked sensitive (`EXTRA_IS_SENSITIVE`), aborts immediately.
 * 2. Marks temporary paste clip with `EXTRA_IS_SENSITIVE = true`.
 * 3. Stores only a short-lived in-memory snapshot + SHA-256 digest (never logged) and restores
 *    within <= 1000ms ONLY if the user hasn't copied something else in the meantime.
 */
class ControlledClipboardHelper(context: Context) {

    private val clipboard = context.getSystemService(ClipboardManager::class.java)

    data class PasteSession(
        val tempHash: String,
        val previousPlainClip: ClipData?,
        val hadPreviousClip: Boolean,
    )

    sealed interface PrepareResult {
        data class Ready(val session: PasteSession) : PrepareResult
        data class Aborted(val reason: String) : PrepareResult
    }

    fun isCurrentClipSensitive(): Boolean {
        val desc = clipboard?.primaryClipDescription ?: return false
        val extras = desc.extras ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false)
        } else {
            extras.getBoolean(EXTRA_IS_SENSITIVE_LEGACY, false)
        }
    }

    fun prepareSensitivePaste(text: String): PrepareResult {
        val mgr = clipboard ?: return PrepareResult.Aborted("系统剪贴板服务不可用")
        if (isCurrentClipSensitive()) {
            return PrepareResult.Aborted("检测到原剪贴板包含敏感内容，已中止受控粘贴")
        }

        val hadPrev = mgr.hasPrimaryClip()
        val prevClip = if (hadPrev) {
            try {
                // Only snapshot plain-text clips; refuse to clone unknown rich/sensitive items blindly.
                val desc = mgr.primaryClipDescription
                if (desc != null && (desc.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN) ||
                        desc.hasMimeType(ClipDescription.MIMETYPE_TEXT_HTML))
                ) {
                    mgr.primaryClip
                } else {
                    return PrepareResult.Aborted("原剪贴板包含非文本内容，已中止以避免覆盖")
                }
            } catch (_: SecurityException) {
                return PrepareResult.Aborted("系统拒绝读取原剪贴板，已中止受控粘贴")
            }
        } else {
            null
        }

        val tempClip = ClipData.newPlainText("aircue_input", text).apply {
            description.extras = PersistableBundle().apply {
                val key = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    ClipDescription.EXTRA_IS_SENSITIVE
                } else {
                    EXTRA_IS_SENSITIVE_LEGACY
                }
                putBoolean(key, true)
            }
        }

        return try {
            mgr.setPrimaryClip(tempClip)
            PrepareResult.Ready(
                PasteSession(
                    tempHash = sha256(text),
                    previousPlainClip = prevClip,
                    hadPreviousClip = hadPrev,
                ),
            )
        } catch (_: SecurityException) {
            PrepareResult.Aborted("系统拒绝写入剪贴板")
        }
    }

    fun restoreAfterPaste(session: PasteSession) {
        val mgr = clipboard ?: return
        try {
            val clip = mgr.primaryClip
            val currentText = clip
                ?.takeIf { it.itemCount > 0 }
                ?.getItemAt(0)
                ?.text
                ?.toString()
            if (currentText != null) {
                if (sha256(currentText) != session.tempHash) {
                    // User copied something else while paste was executing; do NOT overwrite it.
                    return
                }
            } else if (session.hadPreviousClip) {
                // Background read returned null while user had a previous clip; avoid clobbering blindly.
                return
            }
            if (session.hadPreviousClip && session.previousPlainClip != null) {
                mgr.setPrimaryClip(session.previousPlainClip)
            } else {
                mgr.clearPrimaryClip()
            }
        } catch (_: SecurityException) {
            // Best-effort restore; do not crash caller.
        }
    }

    private fun sha256(value: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            val v = b.toInt() and 0xFF
            sb.append(HEX[v ushr 4]).append(HEX[v and 0x0F])
        }
        return sb.toString()
    }

    companion object {
        private const val EXTRA_IS_SENSITIVE_LEGACY = "android.content.extra.IS_SENSITIVE"
        private const val HEX = "0123456789abcdef"
    }
}
