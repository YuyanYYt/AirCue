package com.aircue.android.service

import com.aircue.android.engine.AnnotationOverlayItem
import com.aircue.android.engine.OverlayController
import com.aircue.android.engine.OverlayShape
import com.aircue.android.engine.SteeringPillState
import com.aircue.android.safety.ScreenGeometry

/**
 * Adapts [OverlayManager] to the engine's [OverlayController] contract.
 */
class AndroidOverlayController(
    private val overlayManager: OverlayManager,
) : OverlayController {

    private fun mapAnnotationItems(items: List<AnnotationOverlayItem>): List<OverlayAnnotationItem> =
        items.map { item ->
            OverlayAnnotationItem(
                leftPx = item.bounds.left,
                topPx = item.bounds.top,
                rightPx = item.bounds.right,
                bottomPx = item.bounds.bottom,
                shape = when (item.shape) {
                    OverlayShape.BOX, OverlayShape.RECTANGLE -> "box"
                    OverlayShape.CIRCLE -> "circle"
                    OverlayShape.ARC -> "circle"
                    OverlayShape.LINE, OverlayShape.POLYLINE -> "line"
                    OverlayShape.ARROW -> "arrow"
                    OverlayShape.CROSS -> "cross"
                    OverlayShape.LABEL -> "label"
                },
                label = item.label,
                colorHex = item.color,
            )
        }

    override fun showAnnotations(items: List<AnnotationOverlayItem>, geometry: ScreenGeometry) {
        overlayManager.showAnnotations(mapAnnotationItems(items), geometry)
    }

    override suspend fun showAnnotationsChecked(
        items: List<AnnotationOverlayItem>,
        geometry: ScreenGeometry,
    ): Boolean = overlayManager.showAnnotationsChecked(mapAnnotationItems(items), geometry)

    override fun clearAnnotations() {
        overlayManager.clearAnnotations()
    }

    override suspend fun glidePointer(fromX: Int, fromY: Int, toX: Int, toY: Int, durationMs: Long) {
        overlayManager.glidePointer(fromX, fromY, toX, toY, durationMs)
    }

    override fun pulseClick(x: Int, y: Int) {
        overlayManager.pulseClick(x, y)
    }

    override fun hidePointer() {
        overlayManager.hidePointer()
    }

    override fun updateSteeringPill(state: SteeringPillState) {
        overlayManager.updateSteeringPill(state)
    }

    override suspend fun <T> withHiddenForCapture(
        includeApplicationOverlay: Boolean,
        block: suspend () -> T,
    ): T = overlayManager.withHiddenForCapture(
        hideAnnotations = true,
        hidePillPixels = includeApplicationOverlay,
        block = block,
    )
}
