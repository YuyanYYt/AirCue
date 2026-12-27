package com.aircue.android.service

import com.aircue.android.engine.ClipboardPort
import java.util.concurrent.atomic.AtomicReference

/**
 * Adapts [ControlledClipboardHelper] to the engine's [ClipboardPort] interface.
 * Tracks at most one active temporary paste session in memory (never logged).
 */
class AndroidClipboardPort(
    private val helper: ControlledClipboardHelper,
) : ClipboardPort {

    private val activeSession = AtomicReference<ControlledClipboardHelper.PasteSession?>(null)

    override fun isCurrentClipSensitive(): Boolean = helper.isCurrentClipSensitive()

    override fun snapshotClipHash(): String? = activeSession.get()?.tempHash

    override fun writeTemporarySensitiveText(text: String): Boolean {
        return when (val result = helper.prepareSensitivePaste(text)) {
            is ControlledClipboardHelper.PrepareResult.Ready -> {
                activeSession.set(result.session)
                true
            }
            is ControlledClipboardHelper.PrepareResult.Aborted -> {
                activeSession.set(null)
                false
            }
        }
    }

    override fun restoreIfUnchanged(expectedWrittenText: String): Boolean {
        val session = activeSession.getAndSet(null) ?: return false
        helper.restoreAfterPaste(session)
        return true
    }
}
