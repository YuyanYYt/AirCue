import AppKit

/// The current stream and at most one completed answer the user positioned.
/// Neither the transcript nor either panel becomes an extra model turn.
@MainActor
final class ScreenReplies {
    var onClose: ((UInt64) -> Void)?
    var onRead: ((UInt64) -> Void)?
    var onDragStart: ((CGRect) -> Void)?
    var onDragged: (() -> Void)?
    var onDragEnded: (() -> Void)?
    var onPreferenceChanged: ((ReplyLayout.Size, ReplyTone) -> Void)?
    var backdropTone: ((CGRect, ReplyTone?) -> ReplyTone?)?
    var needsBackdropRefresh: ((CGRect) -> Bool)?
    var onNeedBackdropSample: ((CGRect) -> Void)?
    var preferredSize: ReplyLayout.Size = .regular
    var preferredTone: ReplyTone = .automatic
    var preferredNormalizedCorner: CGPoint? = nil
    private var interactionMode: ReplyInteractionMode = .interactive
    private(set) var avoidanceRect: CGRect?
    private(set) lazy var latest = makePanel()
    private(set) var earlier: ScreenReplyController?
    // At most one non-interactive outgoing window, never a voice target.
    private var outgoing: ScreenReplyController?
    private var secondaryPosition = false

    private var panels: [ScreenReplyController] {
        if let earlier { return [latest, earlier] }
        return [latest]
    }

    private func makePanel(size: ReplyLayout.Size? = nil) -> ScreenReplyController {
        let item = ScreenReplyController(size: size ?? preferredSize)
        item.onClose = { [weak self] in self?.onClose?($0) }
        item.onRead = { [weak self] in self?.onRead?($0) }
        item.onDragStart = { [weak self] rect in self?.onDragStart?(rect) }
        item.onDragged = { [weak self] in self?.onDragged?() }
        item.onDragEnded = { [weak self, weak item] in
            guard let self else { return }
            if let corner = item?.normalizedCorner {
                self.preferredNormalizedCorner = corner
            }
            self.onDragEnded?()
        }
        item.onSizeChanged = { [weak self] newSize in
            guard let self, self.preferredSize != newSize else { return }
            self.preferredSize = newSize
            self.onPreferenceChanged?(self.preferredSize, self.preferredTone)
        }
        item.onToneChanged = { [weak self] newTone in
            guard let self, self.preferredTone != newTone else { return }
            self.preferredTone = newTone
            self.onPreferenceChanged?(self.preferredSize, self.preferredTone)
        }
        item.backdropTone = { [weak self] in self?.backdropTone?($0, $1) }
        item.needsBackdropRefresh = { [weak self] in self?.needsBackdropRefresh?($0) ?? false }
        item.onNeedBackdropSample = { [weak self] in self?.onNeedBackdropSample?($0) }
        item.setInteractionMode(interactionMode)
        item.setAvoidanceRect(avoidanceRect)
        return item
    }

    func controller(_ id: UInt64) -> ScreenReplyController? { panels.first { $0.messageID == id } }
    func siblingFrame(of id: UInt64) -> CGRect? {
        if latest.messageID == id { return earlier?.layoutFrame }
        if earlier?.messageID == id { return latest.layoutFrame }
        return nil
    }
    func targets(at ticks: UInt64) -> [ReplyTarget] {
        var result = [ReplyTarget]()
        if let t = latest.target(at: ticks, isLatest: true) { result.append(t) }
        if let t = earlier?.target(at: ticks, isLatest: false) { result.append(t) }
        return result
    }
    var frame: CGRect? { latest.frame ?? earlier?.frame }
    var automaticFrames: [CGRect] { panels.compactMap { $0.automaticFrame } }

    func keep(_ id: UInt64) -> Bool {
        guard latest.messageID == id, latest.canRetain else { return false }
        let reusable = earlier
        reusable?.hide()
        let scale = latest.size
        earlier = latest
        latest = reusable ?? makePanel(size: scale)
        secondaryPosition = false
        return true
    }

    func show(_ value: String, id: UInt64, on screen: NSScreen, avoiding: [CGRect],
              color: ReplyTone?, hasTarget: Bool, ephemeral: Bool = false) {
        let fresh = latest.messageID != id
        let replacing = latest.messageID != nil && latest.messageID != id && !latest.userPlaced
        if fresh && latest.messageID != nil && latest.userPlaced && earlier == nil && !replacing {
            earlier = latest
            latest = makePanel(size: preferredSize)
        }
        var origin: CGPoint?
        let safe = screen.visibleFrame
        let other = earlier?.layoutFrame
        let paired = other?.intersects(safe) == true
        if !hasTarget {
            if replacing, let prior = latest.anchorPoint, safe.contains(prior) {
                origin = prior
            } else if let other, paired {
                // Reserve a separate band for the follow-up while leaving
                // the moved answer at its exact screen coordinates.
                let upper = other.midY < safe.midY
                origin = CGPoint(x: other.minX + min(84, safe.width * 0.06),
                                 y: safe.minY + safe.height * (upper ? 0.86 : 0.44))
            } else if let corner = preferredNormalizedCorner {
                let inset = safe.insetBy(dx: 8, dy: 8)
                origin = CGPoint(x: inset.minX + min(max(corner.x, 0), 1) * inset.width,
                                 y: inset.maxY - min(max(corner.y, 0), 1) * inset.height)
            } else {
                origin = CGPoint(x: safe.minX + safe.width * 0.36, y: safe.maxY - safe.height * 0.14)
            }
        }
        if fresh {
            secondaryPosition = paired
            if replacing && latest.frame != nil {
                // Wipe the old pixels in parallel with the new first glyph.
                // This is deliberately outside the dispatch and network paths.
                outgoing?.hide()
                outgoing = latest
                outgoing?.retire()
                latest = makePanel(size: preferredSize)
            } else if latest.messageID == nil && latest.size != preferredSize {
                latest.setSize(preferredSize)
            }
        }
        latest.show(value, id: id, on: screen, avoiding: avoiding + [other].compactMap { $0 },
                    color: color ?? (secondaryPosition ? .blue : preferredTone),
                    origin: origin, ephemeral: ephemeral)
        if let avoidanceRect {
            latest.setAvoidanceRect(avoidanceRect, beside: other)
        }
    }

    func applyPersistentTonePreference(_ tone: ReplyTone, persist: Bool = true) {
        let changed = preferredTone != tone
        preferredTone = tone
        if persist && changed {
            onPreferenceChanged?(preferredSize, preferredTone)
        }
        panels.forEach { panel in
            if panel.messageID != nil {
                panel.tint(tone, persist: false)
            }
        }
    }

    func hasActivePanelWithDifferentTone(_ tone: ReplyTone) -> Bool {
        panels.contains { $0.messageID != nil && $0.requestedTone != tone }
    }

    /// Sets the active annotation circle union rect (in global AppKit screen coordinates)
    /// so automatic-anchor bubbles shift away with >= 12pt clearance.
    func setAvoidanceRect(_ rect: CGRect?) {
        let normalized: CGRect? = {
            guard let r = rect,
                  !r.isNull, !r.isEmpty,
                  r.origin.x.isFinite, r.origin.y.isFinite,
                  r.size.width.isFinite, r.size.height.isFinite,
                  r.width > 0, r.height > 0 else {
                return nil
            }
            return r
        }()
        avoidanceRect = normalized
        earlier?.setAvoidanceRect(normalized, beside: latest.layoutFrame)
        latest.setAvoidanceRect(normalized, beside: earlier?.layoutFrame)
    }

    func dismiss(_ id: UInt64) { controller(id)?.retire() }
    func refreshTone(allowSample: Bool = true) { panels.forEach { $0.refreshTone(allowSample: allowSample) } }
    func avoid(_ area: CGRect) {
        // Lay out sequentially. Both answers may otherwise choose the same
        // empty spot when a single selection covers their original frames.
        earlier?.avoid(area, beside: latest.layoutFrame)
        latest.avoid(area, beside: earlier?.layoutFrame)
    }
    func screensChanged() { panels.forEach { $0.screensChanged() } }

    func setInteractionMode(_ mode: ReplyInteractionMode) {
        interactionMode = mode
        if mode != .interactive { outgoing?.hide(); outgoing = nil }
        panels.forEach { $0.setInteractionMode(mode) }
    }

    /// Temporary bridge until Application.swift switches to setInteractionMode(_:).
    func setInteraction(suspend: Bool) {
        setInteractionMode(suspend ? .hidden : .interactive)
    }

    /// Enforces pass-through and dodges non-dragging bubbles away from `rect`.
    /// Returns true if the user is actively dragging a bubble overlapping `rect`.
    @discardableResult
    func prepareForPointerTarget(_ rect: CGRect) -> Bool {
        setInteractionMode(.passThrough)
        let draggingOverlap = panels.contains { $0.isDraggingOverlapping(rect) }
        if let earlier, !earlier.isUserDragging {
            earlier.avoid(rect, beside: latest.layoutFrame)
        }
        if !latest.isUserDragging {
            latest.avoid(rect, beside: earlier?.layoutFrame)
        }
        return draggingOverlap
    }

    /// Clears non-pinned bubbles while preserving user-placed answers across unrelated tasks.
    func clearUnpinned() {
        outgoing?.hide()
        outgoing = nil
        if let earlier, !earlier.userPlaced {
            earlier.hide()
            self.earlier = nil
        }
        if !latest.userPlaced {
            latest.hide()
        }
        if earlier == nil {
            secondaryPosition = false
        }
    }

    func hide() {
        panels.forEach { $0.hide() }
        outgoing?.hide()
        outgoing = nil
        earlier = nil
        secondaryPosition = false
    }
}
