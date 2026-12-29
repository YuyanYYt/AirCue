package com.aircue.android.service

import com.aircue.android.engine.ClipboardPort

/**
 * Adapts [ControlledClipboardHelper] to the engine's [ClipboardPort] interface.
 * Tracks at most one active temporary paste session in memory (never logged) and guards
 * concurrent callers so an unrelated/aborted session never clobbers another paste session.
 */
class AndroidClipboardPort(
    private val helper: ControlledClipboardHelper,
) : ClipboardPort {

    private val lock = Any()
    private var activeSession: ControlledClipboardHelper.PasteSession? = null

    override fun isCurrentClipSensitive(): Boolean = helper.isCurrentClipSensitive()

    override fun snapshotClipHash(): String? = synchronized(lock) { activeSession?.tempHash }

    override fun writeTemporarySensitiveText(text: String): Boolean {
        return when (val result = helper.prepareSensitivePaste(text)) {
            is ControlledClipboardHelper.PrepareResult.Ready -> {
                synchronized(lock) {
                    activeSession = result.session
                }
                true
            }
            is ControlledClipboardHelper.PrepareResult.Aborted -> {
                false
            }
        }
    }

    override fun restoreIfUnchanged(expectedWrittenText: String): Boolean {
        val expectedHash = ControlledClipboardHelper.sha256Hex(expectedWrittenText)
        val session = synchronized(lock) {
            val cur = activeSession ?: return false
            if (!ClipboardRestoreGuard.matchesExpectedSessionHash(cur.tempHash, expectedHash)) {
                return false
            }
            activeSession = null
            cur
        }
        return helper.restoreAfterPasteChecked(session)
    }
}
