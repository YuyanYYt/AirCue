import AppKit

private extension ReplyTone {
    var fill: NSColor {
        switch self {
        case .white, .automatic: return .white
        case .black: return NSColor(srgbRed: 0.085, green: 0.085, blue: 0.095, alpha: 1)
        case .blue: return NSColor(srgbRed: 0, green: 0.52, blue: 1, alpha: 1)
        }
    }
    var strokeColor: NSColor {
        switch self {
        case .white, .automatic: return NSColor(white: 0, alpha: 0.14)
        case .black: return NSColor(white: 1, alpha: 0.18)
        case .blue: return NSColor(white: 1, alpha: 0.22)
        }
    }
    var ink: NSColor { self == .black || self == .blue ? .white : .black }
}

/// AppKit coordinates (points, origin at the bottom left). Keep an actual top-left
/// anchor while the answer wraps, even when the user has moved it to another screen.
enum ReplyLayout {
    enum Size: Int, CaseIterable, Codable, Sendable {
        case compact, regular, large, extraLarge
        var scale: CGFloat { [0.8, 1, 1.45, 2.1][rawValue] }
        var font: CGFloat { 19 * scale }
        var width: CGFloat { 380 * scale }
        func stepped(_ change: Int) -> Size {
            Size(rawValue: min(max(0, rawValue + change), Size.allCases.count - 1)) ?? self
        }
    }

    static func frame(size: CGSize, screen: CGRect, anchor: CGPoint?, avoiding: [CGRect]) -> CGRect {
        let safe = screen.insetBy(dx: 8, dy: 8)
        let w = min(size.width, safe.width), h = min(size.height, safe.height)
        func fit(_ corner: CGPoint) -> CGRect {
            CGRect(x: min(max(corner.x.rounded(), safe.minX), safe.maxX - w),
                   y: min(max((corner.y - h).rounded(), safe.minY), safe.maxY - h),
                   width: w, height: h)
        }
        if let anchor { return fit(anchor) }

        // Present near the thing being explained, trying both sides before
        // falling back to the edges. No screen capture or inference for placement.
        var choices = [CGPoint]()
        if let target = avoiding.first {
            choices += [
                CGPoint(x: target.maxX + 16, y: target.midY + h / 2),
                CGPoint(x: target.minX - w - 16, y: target.midY + h / 2),
                CGPoint(x: target.midX - w / 2, y: target.minY - 16),
                CGPoint(x: target.midX - w / 2, y: target.maxY + 16 + h)
            ]
        }
        if avoiding.first == nil {
            choices.append(CGPoint(x: safe.minX + safe.width * 0.365, y: safe.maxY - safe.height * 0.14))
        }
        for y in [safe.maxY - 56, safe.minY + h + 12] {
            for x in [safe.maxX - w - 12, safe.minX + 12, safe.midX - w / 2] {
                choices.append(CGPoint(x: x, y: y))
            }
        }
        func overlap(_ rect: CGRect) -> CGFloat {
            avoiding.reduce(CGFloat.zero) { sum, occupied in
                let cut = rect.intersection(occupied.insetBy(dx: -6, dy: -6))
                return sum + (cut.isNull ? 0 : cut.width * cut.height)
            }
        }
        return choices.map(fit).min { overlap($0) < overlap($1) } ?? fit(safe.origin)
    }

    static func nonOverlappingFrame(
        size: CGSize,
        screen: CGRect,
        avoiding: [CGRect],
        preferredNear: CGRect? = nil,
        beside other: CGRect? = nil
    ) -> CGRect? {
        let safe = screen.insetBy(dx: 8, dy: 8)
        let w = size.width, h = size.height
        guard w <= safe.width + 0.5, h <= safe.height + 0.5 else { return nil }
        let fitW = min(w, safe.width), fitH = min(h, safe.height)
        func fit(_ corner: CGPoint) -> CGRect {
            CGRect(x: min(max(corner.x.rounded(), safe.minX), safe.maxX - fitW),
                   y: min(max((corner.y - fitH).rounded(), safe.minY), safe.maxY - fitH),
                   width: fitW, height: fitH)
        }
        var choices = [CGPoint]()
        if let target = avoiding.first {
            choices += [
                CGPoint(x: target.maxX + 16, y: target.midY + fitH / 2),
                CGPoint(x: target.minX - fitW - 16, y: target.midY + fitH / 2),
                CGPoint(x: target.midX - fitW / 2, y: target.minY - 16),
                CGPoint(x: target.midX - fitW / 2, y: target.maxY + 16 + fitH),
                CGPoint(x: target.maxX + 16, y: safe.maxY - 12),
                CGPoint(x: target.minX - fitW - 16, y: safe.maxY - 12),
                CGPoint(x: target.maxX + 16, y: safe.minY + fitH + 12),
                CGPoint(x: target.minX - fitW - 16, y: safe.minY + fitH + 12)
            ]
        }
        for y in [safe.maxY - 56, safe.maxY - 12, safe.minY + fitH + 12] {
            for x in [safe.maxX - fitW - 12, safe.minX + 12, safe.midX - fitW / 2] {
                choices.append(CGPoint(x: x, y: y))
            }
        }
        var candidates = choices.map(fit)
        if let other, let ref = preferredNear {
            let dySign: CGFloat = ref.midY > other.midY ? 1 : -1
            var shifted = [CGRect]()
            for candidate in candidates where abs(candidate.midY - other.midY) < 1 {
                let delta = dySign * (candidate.height + 8)
                shifted.append(candidate.offsetBy(dx: 0, dy: delta))
                shifted.append(candidate.offsetBy(dx: 0, dy: -delta))
            }
            let bounds = safe.insetBy(dx: -0.5, dy: -0.5)
            candidates += shifted.filter { bounds.contains($0) }
        }
        let bounds = safe.insetBy(dx: -0.5, dy: -0.5)
        func clear(_ rect: CGRect, margin: CGFloat) -> Bool {
            bounds.contains(rect) && !avoiding.contains { rect.intersects($0.insetBy(dx: -margin, dy: -margin)) }
        }
        func distance(_ rect: CGRect) -> CGFloat {
            guard let ref = preferredNear else { return 0 }
            return hypot(rect.midX - ref.midX, rect.midY - ref.midY)
        }
        for margin in [CGFloat(6), CGFloat(0)] {
            let valid = candidates.filter { clear($0, margin: margin) }
            if let best = valid.min(by: { distance($0) < distance($1) }) {
                return best
            }
        }
        return nil
    }
}

enum ReplyInteractionMode: Equatable, Sendable {
    case interactive, passThrough, hidden
}

enum ReplyMoveOutcome: Equatable, Sendable {
    case moved, edgeClamped, unavailable
}

private final class ReplyPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Keep measuring, drawing and locating the final line in one TextKit layout.
private final class ReplyLetters: NSView {
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("AirCue 回复")
    }
    required init?(coder: NSCoder) { nil }

    func clear() {
        storage.setAttributedString(NSAttributedString())
        setAccessibilityValue("")
        needsDisplay = true
    }

    func typeset(_ value: String, limit: CGFloat, font: CGFloat, ink: NSColor) -> (CGSize, CGRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.minimumLineHeight = (font * 1.55).rounded(.toNearestOrEven)
        container.containerSize = CGSize(width: limit, height: CGFloat.greatestFiniteMagnitude)
        storage.setAttributedString(NSAttributedString(string: value, attributes: [
            .font: NSFont.systemFont(ofSize: font, weight: .medium),
            .foregroundColor: ink, .paragraphStyle: paragraph,
            .baselineOffset: (font * 0.18).rounded()
        ]))
        manager.ensureLayout(for: container)
        let area = manager.usedRect(for: container)
        var last = CGRect.zero
        if manager.numberOfGlyphs > 0 {
            last = manager.lineFragmentUsedRect(forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil)
        }
        if value.last?.isNewline == true {
            last = CGRect(x: 0, y: last.maxY, width: 0, height: paragraph.minimumLineHeight)
        }
        setAccessibilityValue(value)
        needsDisplay = true
        return (CGSize(width: max(1, ceil(area.maxX)), height: ceil(max(area.maxY, last.maxY))), last)
    }

    func recolor(_ ink: NSColor) {
        storage.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: storage.length))
        needsDisplay = true
    }

    func topVisibleCharacterAnchor(forOffset y: CGFloat) -> (charIndex: Int, dy: CGFloat)? {
        guard manager.numberOfGlyphs > 0, storage.length > 0 else { return nil }
        let clampedY = max(0, y)
        let glyphIndex = manager.glyphIndex(
            for: CGPoint(x: 0, y: clampedY),
            in: container,
            fractionOfDistanceThroughGlyph: nil
        )
        let safeGlyph = min(max(0, glyphIndex), manager.numberOfGlyphs - 1)
        let lineRect = manager.lineFragmentUsedRect(forGlyphAt: safeGlyph, effectiveRange: nil)
        let charIndex = manager.characterIndexForGlyph(at: safeGlyph)
        return (charIndex: min(max(0, charIndex), storage.length - 1), dy: clampedY - lineRect.minY)
    }

    func scrollOffset(forCharacterAnchor charIndex: Int, dy: CGFloat) -> CGFloat? {
        guard manager.numberOfGlyphs > 0, storage.length > 0 else { return nil }
        let safeChar = min(max(0, charIndex), storage.length - 1)
        let glyphIndex = manager.glyphIndexForCharacter(at: safeChar)
        let safeGlyph = min(max(0, glyphIndex), manager.numberOfGlyphs - 1)
        let lineRect = manager.lineFragmentUsedRect(forGlyphAt: safeGlyph, effectiveRange: nil)
        return lineRect.minY + dy
    }

    override func draw(_ dirtyRect: NSRect) {
        let range = manager.glyphRange(forBoundingRect: dirtyRect, in: container)
        manager.drawGlyphs(forGlyphRange: range, at: .zero)
    }
}

/// Grow around the visible prefix. The trailing dot follows the last line,
/// switching to the surface color when there is no room for it inside.
private final class ReplySurface: NSView {
    var onDragStart: (() -> Void)?
    var onMove: ((CGPoint, CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onScale: ((Int) -> Void)?
    var onRead: (() -> Void)?
    var dragging: Bool { grab != nil }
    let controls = NSView()
    let scroll = NSScrollView()
    let body = ReplyLetters()
    private let fill = CAShapeLayer()
    private let dot = CAShapeLayer()
    private var tail: (card: CGRect, line: CGRect, scale: CGFloat)?
    private var finishDot: Task<Void, Never>?
    private(set) var tone: ReplyTone = .white
    private var showDot = true
    private var layingOut = false
    var card: CGRect? { tail?.card }
    var dotVisible: Bool { showDot && !dot.isHidden && tail != nil }
    private var grab: CGPoint?
    private var magnification: CGFloat = 0
    private var linger: Task<Void, Never>?
    private var tracking: NSTrackingArea?
    private var lastPointer: NSPoint?
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        fill.fillColor = ReplyTone.white.fill.cgColor
        fill.strokeColor = ReplyTone.white.strokeColor.cgColor
        fill.lineWidth = 1
        fill.shadowColor = NSColor.black.cgColor
        fill.shadowOffset = CGSize(width: 0, height: 1.5)
        fill.shadowOpacity = 0.14
        fill.shadowRadius = 4
        layer?.addSublayer(fill)
        layer?.addSublayer(dot)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = body
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
        controls.isHidden = true
        addSubview(controls)
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ color: ReplyTone) {
        guard color != tone else { return }
        let previousFill = fill.fillColor
        let previousStroke = fill.strokeColor
        let shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window?.isVisible == true && tail != nil
        tone = color
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.fillColor = color.fill.cgColor
        fill.strokeColor = color.strokeColor.cgColor
        body.recolor(color.ink)
        scroll.scrollerKnobStyle = (color == .white || color == .automatic) ? .dark : .light
        CATransaction.commit()
        if shouldAnimate {
            fill.removeAnimation(forKey: "toneFill")
            fill.removeAnimation(forKey: "toneStroke")
            let fillAnim = CABasicAnimation(keyPath: "fillColor")
            fillAnim.fromValue = previousFill
            fillAnim.toValue = color.fill.cgColor
            fillAnim.duration = 0.18
            fillAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fill.add(fillAnim, forKey: "toneFill")
            let strokeAnim = CABasicAnimation(keyPath: "strokeColor")
            strokeAnim.fromValue = previousStroke
            strokeAnim.toValue = color.strokeColor.cgColor
            strokeAnim.duration = 0.18
            strokeAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fill.add(strokeAnim, forKey: "toneStroke")
        }
        refreshTail()
    }

    func beginLayout() { layingOut = true }

    func paint(card: CGRect, last: CGRect, scale: CGFloat) {
        let opening = tail == nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        let radius = min(card.height / 2, 22 * scale)
        fill.path = CGPath(roundedRect: card, cornerWidth: radius, cornerHeight: radius, transform: nil)
        fill.shadowPath = fill.path
        CATransaction.commit()
        tail = (card, last, scale)
        if !controls.isHidden, let lastPointer, let window,
           !hoverContains(convert(window.convertPoint(fromScreen: lastPointer), from: nil)) {
            leaveCard()
        }
        layingOut = false
        refreshTail()
        if opening {
            // Start at the first letter, without delaying the text stream.
            let start = CGPoint(x: card.minX + 14 * scale, y: card.midY)
            let shape = CABasicAnimation(keyPath: "path")
            let r = 12 * scale
            shape.fromValue = CGPath(roundedRect: CGRect(x: start.x-r, y: start.y-r, width: 2*r, height: 2*r),
                                     cornerWidth: r, cornerHeight: r, transform: nil)
            shape.duration = 0.13
            shape.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fill.add(shape, forKey: "open")
            let cursor = CABasicAnimation(keyPath: "path")
            cursor.fromValue = CGPath(ellipseIn: CGRect(x: start.x-r/2, y: start.y-r/2, width: r, height: r), transform: nil)
            cursor.duration = 0.13
            dot.add(cursor, forKey: "open")
            let appear = CABasicAnimation(keyPath: "opacity")
            appear.fromValue = 0
            appear.duration = 0.13
            scroll.layer?.add(appear, forKey: "open")
        }
    }

    func typing(_ active: Bool) {
        finishDot?.cancel()
        finishDot = nil
        showDot = true
        refreshTail()
        guard !active else { return }
        finishDot = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(930)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.showDot = false
            self.refreshTail()
        }
    }

    @objc private func viewportChanged() {
        guard !layingOut else { return }
        refreshTail()
        onRead?()
    }

    private func refreshTail() {
        guard let (card, line, scale) = tail else { return }
        let last = line.offsetBy(dx: scroll.frame.minX, dy: scroll.frame.minY - scroll.documentVisibleRect.minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = bounds
        let r = 8.5 * scale
        let inside = last.maxX + 2 * r + 3 * scale <= card.maxX
        let x = inside ? last.maxX + r + scale : card.maxX + 2 * r
        if inside {
            dot.fillColor = tone.ink.cgColor
            dot.strokeColor = nil
            dot.lineWidth = 0
            dot.shadowOpacity = 0
        } else {
            dot.fillColor = tone.fill.cgColor
            dot.strokeColor = tone.strokeColor.cgColor
            dot.lineWidth = 1
            dot.shadowColor = NSColor.black.cgColor
            dot.shadowOpacity = 0.14
            dot.shadowRadius = 4
            dot.shadowOffset = CGSize(width: 0, height: 1.5)
        }
        dot.path = CGPath(ellipseIn: CGRect(x: x - r, y: last.midY - r, width: 2 * r, height: 2 * r), transform: nil)
        dot.isHidden = !showDot || last.midY - r < scroll.frame.minY || last.midY + r > scroll.frame.maxY
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }
    private func hoverContains(_ point: CGPoint) -> Bool {
        if fill.path?.contains(point) == true { return true }
        // Only an already revealed control has a path across the transparent
        // corner. A slow pointer can reach the button without retriggering it.
        guard !controls.isHidden, let tail else { return false }
        let r = min(tail.card.height / 2, 22 * tail.scale)
        let corner = CGRect(origin: tail.card.origin, size: CGSize(width: r, height: r))
        return controls.frame.union(corner).contains(point)
    }

    // AppKit also sends mouseEntered when a window grows or moves under a
    // stationary cursor. Only pointer motion over the painted card may reveal ×.
    override func mouseMoved(with event: NSEvent) {
        guard let window, event.window === window, !window.ignoresMouseEvents else { return }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        guard screenPoint != lastPointer else { return }
        lastPointer = screenPoint
        let point = convert(event.locationInWindow, from: nil)
        guard hoverContains(point) else { leaveCard(); return }
        guard controls.isHidden || linger != nil else { return }
        linger?.cancel()
        linger = nil
        controls.layer?.removeAllAnimations()
        controls.alphaValue = 1
        controls.isHidden = false
    }
    override func mouseExited(with event: NSEvent) {
        lastPointer = nil
        leaveCard()
    }
    private func leaveCard() {
        guard !controls.isHidden, linger == nil else { return }
        linger = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(420))
            guard let self, !Task.isCancelled else { return }
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                await NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    self.controls.animator().alphaValue = 0
                }
            }
            guard !Task.isCancelled else { return }
            self.controls.isHidden = true
            self.linger = nil
        }
    }
    func resetHover() {
        lastPointer = NSEvent.mouseLocation
        linger?.cancel()
        linger = nil
        controls.layer?.removeAllAnimations()
        controls.isHidden = true
        controls.alphaValue = 1
    }
    func cancelDrag() {
        grab = nil
    }
    func reset() {
        resetHover()
        finishDot?.cancel()
        finishDot = nil
        showDot = true
        fill.removeAllAnimations()
        scroll.layer?.removeAnimation(forKey: "open")
        dot.removeAllAnimations()
        tail = nil
        grab = nil
        magnification = 0
    }
    override func resetCursorRects() { addCursorRect(scroll.frame, cursor: .openHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard hoverContains(local) else { return nil }
        guard let hit = super.hitTest(point) else { return nil }
        if hit.isDescendant(of: controls) || hit is NSScroller { return hit }
        if let bar = scroll.verticalScroller, hit.isDescendant(of: bar) { return hit }
        return self
    }
    override func mouseDown(with event: NSEvent) {
        guard let window, !window.ignoresMouseEvents else { return }
        let p = window.convertPoint(toScreen: event.locationInWindow)
        grab = CGPoint(x: p.x - window.frame.minX, y: p.y - window.frame.maxY)
        onDragStart?()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let window, let grab else { return }
        let p = window.convertPoint(toScreen: event.locationInWindow)
        onMove?(CGPoint(x: p.x - grab.x, y: p.y - grab.y), p)
    }
    override func mouseUp(with event: NSEvent) {
        let wasDragging = grab != nil
        grab = nil
        if wasDragging { onDragEnd?() }
        onRead?()
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            guard event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { return }
            if event.phase == .began || !event.hasPreciseScrollingDeltas { magnification = 0 }
            magnification += event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.2)
            if abs(magnification) >= 0.18 {
                onScale?(magnification > 0 ? 1 : -1)
                magnification = 0
            }
            return
        }
        let limit = body.frame.height - scroll.contentView.bounds.height
        guard limit > 0 else { return }
        onRead?()
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 22)
        let offset = min(limit, max(0, scroll.documentVisibleRect.minY - delta))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnification = 0 }
        magnification += event.magnification
        if abs(magnification) >= 0.18 {
            onScale?(magnification > 0 ? 1 : -1)
            magnification = 0
        }
    }
}

private final class ReplyButton: NSButton {
    var currentID: (() -> UInt64?)?
    private(set) var pressedID: UInt64?
    override func mouseDown(with event: NSEvent) {
        pressedID = currentID?()
        defer { pressedID = nil }
        super.mouseDown(with: event)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class ScreenReplyController {
    var onClose: ((UInt64) -> Void)?
    var onRead: ((UInt64) -> Void)?
    var onDragStart: ((CGRect) -> Void)?
    var onDragged: (() -> Void)?
    var onDragEnded: (() -> Void)?
    var onSizeChanged: ((ReplyLayout.Size) -> Void)?
    var onToneChanged: ((ReplyTone) -> Void)?
    var backdropTone: ((CGRect, ReplyTone?) -> ReplyTone?)?
    var needsBackdropRefresh: ((CGRect) -> Bool)?
    var onNeedBackdropSample: ((CGRect) -> Void)?

    private(set) var size: ReplyLayout.Size = .regular
    private(set) var text = ""
    private let panel: NSPanel
    private let surface = ReplySurface()
    private let reveal = ReplyReveal()
    private let close = ReplyButton()
    private var anchor: CGPoint?
    private var dodgeOrigin: CGPoint?
    private var dodgeArea: CGRect?
    private var circleAvoidanceRect: CGRect?
    private var circleDodgeOrigin: CGPoint?
    private var temporarilyHiddenForDodge = false
    private var preferredScreen: NSScreen?
    private var obstacles = [CGRect]()
    private(set) var userPlaced = false
    private(set) var originWasEphemeral = false
    private(set) var interactionMode: ReplyInteractionMode = .interactive
    private var pendingInteractionMode: ReplyInteractionMode?
    private nonisolated(unsafe) var registeredPassThroughWindowNumber: Int?
    private var frameAnimationToken: UInt64 = 0
    private(set) var messageID: UInt64?
    private(set) var requestedTone: ReplyTone = .automatic
    private var hasResolvedAutomaticTone = false
    private var lastToneRefreshSize: CGSize = .zero
    private var wipe: Task<Void, Never>?
    var tone: ReplyTone { surface.tone }
    var dotVisible: Bool { surface.dotVisible }
    var isUserDragging: Bool { surface.dragging }
    var automaticFrame: CGRect? {
        guard requestedTone == .automatic, messageID != nil, panel.isVisible,
              interactionMode == .interactive else { return nil }
        return panel.frame
    }
    // Session checks that the model has finished. The local typing animation
    // and temporary suspension for input must not disqualify a moved answer.
    var canRetain: Bool { userPlaced && shownAt != 0 && messageID != nil }
    var layoutFrame: CGRect? { (messageID == nil || temporarilyHiddenForDodge) ? nil : panel.frame }
    private var shownAt: UInt64 = 0

    func wasVisible(_ id: UInt64, at ticks: UInt64) -> Bool {
        id == messageID && panel.isVisible && shownAt <= ticks
    }

    func isDraggingOverlapping(_ rect: CGRect) -> Bool {
        guard surface.dragging, messageID != nil, panel.isVisible else { return false }
        return panel.frame.intersects(rect)
    }

    var frame: CGRect? { messageID != nil && panel.isVisible ? panel.frame : nil }
    var anchorPoint: CGPoint? { anchor }
    var normalizedCorner: CGPoint? {
        guard userPlaced, let corner = anchor,
              let safe = activeScreen()?.visibleFrame.insetBy(dx: 8, dy: 8),
              safe.width > 0, safe.height > 0 else { return nil }
        let nx = min(max((corner.x - safe.minX) / safe.width, 0), 1)
        let ny = min(max((safe.maxY - corner.y) / safe.height, 0), 1)
        return CGPoint(x: nx, y: ny)
    }

    private func activeScreen() -> NSScreen? {
        if let preferredScreen, NSScreen.screens.contains(where: { $0 == preferredScreen }) {
            return preferredScreen
        }
        return panel.screen ?? NSScreen.main
    }

    private func normalizedScreenRect(for rect: CGRect) -> CGRect {
        guard let sf = activeScreen()?.frame, sf.width > 0, sf.height > 0 else { return .zero }
        let minX = min(max((rect.minX - sf.minX) / sf.width, 0), 1)
        let maxX = min(max((rect.maxX - sf.minX) / sf.width, 0), 1)
        let minY = min(max((sf.maxY - rect.maxY) / sf.height, 0), 1)
        let maxY = min(max((sf.maxY - rect.minY) / sf.height, 0), 1)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    private func setPanelIgnoresMouseEvents(_ passThrough: Bool) {
        panel.ignoresMouseEvents = passThrough
        let current = panel.windowNumber
        if let old = registeredPassThroughWindowNumber, !passThrough || old != current {
            PassThroughWindowRegistry.set(old, passThrough: false)
            registeredPassThroughWindowNumber = nil
        }
        if passThrough, current > 0 {
            PassThroughWindowRegistry.set(current, passThrough: true)
            registeredPassThroughWindowNumber = current
        }
    }

    private func cancelPanelAnimation() {
        frameAnimationToken &+= 1
        if panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                panel.animator().setFrame(panel.frame, display: false)
            }
        }
    }

    private func animatePanelFrame(to rect: CGRect, refreshToneOnComplete: Bool = true) {
        cancelPanelAnimation()
        guard panel.frame != rect else {
            if refreshToneOnComplete { refreshTone() }
            return
        }
        let token = frameAnimationToken
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !panel.isVisible {
            panel.setFrame(rect, display: true)
            if refreshToneOnComplete { refreshTone() }
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(rect, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.frameAnimationToken == token, self.messageID != nil else { return }
                if refreshToneOnComplete { self.refreshTone() }
            }
        })
    }

    deinit {
        if let old = registeredPassThroughWindowNumber {
            PassThroughWindowRegistry.set(old, passThrough: false)
        }
    }

    func target(at ticks: UInt64, isLatest: Bool = true) -> ReplyTarget? {
        guard let id = messageID, wasVisible(id, at: ticks) else { return nil }
        let rect = panel.frame
        return ReplyTarget(
            id: id,
            centerY: rect.midY,
            tone: tone,
            frame: rect,
            normalizedRect: normalizedScreenRect(for: rect),
            size: size,
            userPlaced: userPlaced,
            originWasEphemeral: originWasEphemeral,
            isLatest: isLatest
        )
    }
    var reading: Bool {
        (interactionMode != .interactive && !text.isEmpty) || reveal.animating || surface.dragging || close.pressedID != nil
    }

    private func markRead() {
        if let id = messageID { onRead?(id) }
    }

    private func refreshToneIfNeeded(force: Bool, allowSample: Bool = true) {
        if force {
            refreshTone(allowSample: allowSample)
            return
        }
        guard let card = surface.card else { return }
        if abs(card.width - lastToneRefreshSize.width) >= 48 ||
            abs(card.height - lastToneRefreshSize.height) >= 24 {
            refreshTone(allowSample: allowSample)
        }
    }

    init(size: ReplyLayout.Size = .regular) {
        self.size = size
        panel = ReplyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.acceptsMouseMovedEvents = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.sharingType = .readOnly
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = surface
        reveal.onChange = { [weak self] in
            guard let self else { return }
            self.layout(followTail: true)
            if !self.reveal.animating {
                self.surface.typing(false)
                self.refreshTone()
                self.markRead()
            } else {
                self.refreshToneIfNeeded(force: false)
            }
        }
        surface.onRead = { [weak self] in self?.markRead() }
        surface.onDragStart = { [weak self] in
            guard let self else { return }
            self.onDragStart?(self.panel.frame)
        }
        close.currentID = { [weak self] in self?.messageID }
        surface.onMove = { [weak self] corner, pointer in
            self?.move(to: corner, pointer: pointer)
            self?.onDragged?()
        }
        surface.onDragEnd = { [weak self] in
            guard let self else { return }
            let pending = self.pendingInteractionMode
            self.pendingInteractionMode = nil
            if let pending {
                self.setInteractionMode(pending)
            } else {
                self.refreshTone(allowSample: self.interactionMode == .interactive)
            }
            self.onDragEnded?()
        }
        surface.onScale = { [weak self] in self?.resize(by: $0) }
        close.title = ""
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭回复")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        close.imagePosition = .imageOnly
        close.isBordered = false
        close.contentTintColor = .white
        close.setAccessibilityLabel("关闭回复")
        close.target = self
        close.action = #selector(dismiss)
        close.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        close.wantsLayer = true
        close.layer?.backgroundColor = NSColor(srgbRed: 0.27, green: 0.27, blue: 0.27, alpha: 1).cgColor
        close.layer?.cornerRadius = 10
        close.layer?.borderWidth = 1
        close.layer?.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        close.layer?.shadowColor = NSColor.black.cgColor
        close.layer?.shadowOpacity = 0.22
        close.layer?.shadowRadius = 3
        close.layer?.shadowOffset = CGSize(width: 0, height: 1)
        surface.controls.addSubview(close)
    }

    func show(_ value: String, id: UInt64, on screen: NSScreen, avoiding: [CGRect],
              color: ReplyTone? = nil, origin: CGPoint? = nil, ephemeral: Bool = false) {
        guard !value.isEmpty else { hide(); return }
        let fresh = messageID != id
        if fresh {
            if wipe != nil { hide() }
            pendingInteractionMode = nil
            surface.cancelDrag()
            messageID = id
            shownAt = 0
            userPlaced = false
            originWasEphemeral = ephemeral
            dodgeOrigin = nil
            dodgeArea = nil
            circleDodgeOrigin = nil
            temporarilyHiddenForDodge = false
            lastToneRefreshSize = .zero
            surface.reset()
            requestedTone = color ?? .automatic
            hasResolvedAutomaticTone = false
            surface.apply(requestedTone == .automatic ? .white : requestedTone)
            setPanelIgnoresMouseEvents(interactionMode != .interactive)
            panel.alphaValue = interactionMode == .passThrough ? 0.90 : 1
            if interactionMode == .passThrough { surface.controls.isHidden = true }
            if interactionMode == .hidden { panel.orderOut(nil) }
        } else if ephemeral {
            originWasEphemeral = true
        }
        if fresh || preferredScreen == nil {
            preferredScreen = screen
            anchor = origin
        }
        obstacles = avoiding
        let extending = !fresh && value.hasPrefix(text)
        let didUpdateText = fresh || text != value
        if didUpdateText {
            text = value
            reveal.accept(value, restart: !extending, instant: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            layout(resetScroll: !extending, followTail: true)
            surface.typing(reveal.animating)
            // Apply any already-cached tone before showing to avoid a flash;
            // sampling happens once the panel is actually visible.
            refreshToneIfNeeded(force: fresh || !reveal.animating, allowSample: panel.isVisible)
            if !reveal.animating { markRead() }
        }
        if interactionMode != .hidden {
            setPanelIgnoresMouseEvents(interactionMode == .passThrough)
            panel.alphaValue = interactionMode == .passThrough ? 0.90 : 1
            if interactionMode == .passThrough { surface.controls.isHidden = true }
            if fresh || !panel.isVisible { shownAt = DispatchTime.now().uptimeNanoseconds }
            if !panel.isVisible && !temporarilyHiddenForDodge {
                panel.orderFrontRegardless()
                setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
                if didUpdateText { refreshTone(allowSample: interactionMode == .interactive) }
            }
        }
    }

    func applyPersistentTonePreference(_ tone: ReplyTone, persist: Bool = true) {
        tint(tone, persist: persist)
    }

    func tint(_ color: ReplyTone, persist: Bool = false) {
        requestedTone = color
        hasResolvedAutomaticTone = false
        refreshTone(fallback: .white)
        markRead()
        if persist {
            onToneChanged?(color)
        }
    }

    func refreshTone(fallback: ReplyTone? = nil, allowSample: Bool = true) {
        guard messageID != nil, let card = surface.card else { return }
        lastToneRefreshSize = card.size
        if requestedTone == .automatic {
            let region = panel.convertToScreen(surface.convert(card, to: nil))
            let sampled = backdropTone?(region, hasResolvedAutomaticTone ? tone : nil)
            if sampled != nil { hasResolvedAutomaticTone = true }
            if allowSample, panel.isVisible, interactionMode == .interactive, !surface.dragging,
               sampled == nil || needsBackdropRefresh?(region) == true {
                onNeedBackdropSample?(region)
            }
            surface.apply(sampled ?? fallback ?? tone)
        } else {
            surface.apply(requestedTone)
        }
    }

    /// Remove input ownership immediately. Only the pixels keep moving for
    /// the wipe. A new answer or a desktop operation cancels it synchronously.
    func retire() {
        guard messageID != nil else { return }
        guard panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer = surface.layer else { hide(); return }
        cancelPanelAnimation()
        reveal.reset()
        messageID = nil
        text = ""
        hasResolvedAutomaticTone = false
        lastToneRefreshSize = .zero
        setPanelIgnoresMouseEvents(true)
        surface.controls.isHidden = true
        let mask = CALayer()
        mask.anchorPoint = CGPoint(x: 1, y: 0.5)
        mask.position = CGPoint(x: layer.bounds.maxX, y: layer.bounds.midY)
        mask.backgroundColor = NSColor.black.cgColor
        mask.bounds = CGRect(origin: .zero, size: CGSize(width: 0, height: layer.bounds.height))
        let part = CABasicAnimation(keyPath: "bounds.size.width")
        part.fromValue = layer.bounds.width
        part.toValue = 0
        part.duration = 0.185
        part.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.mask = mask
        mask.add(part, forKey: "wipe")
        CATransaction.commit()
        wipe = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(190)) } catch { return }
            guard !Task.isCancelled, let self, self.messageID == nil else { return }
            self.hide()
        }
    }

    func hide() {
        wipe?.cancel()
        wipe = nil
        cancelPanelAnimation()
        panel.orderOut(nil)
        surface.layer?.mask = nil
        setPanelIgnoresMouseEvents(false)
        panel.alphaValue = interactionMode == .passThrough ? 0.90 : 1
        pendingInteractionMode = nil
        reveal.reset()
        text = ""
        messageID = nil
        hasResolvedAutomaticTone = false
        lastToneRefreshSize = .zero
        surface.reset()
        surface.body.clear()
        anchor = nil
        dodgeOrigin = nil
        dodgeArea = nil
        circleDodgeOrigin = nil
        temporarilyHiddenForDodge = false
        preferredScreen = nil
        obstacles.removeAll()
        userPlaced = false
        originWasEphemeral = false
    }

    func setInteractionMode(_ mode: ReplyInteractionMode) {
        switch mode {
        case .interactive:
            let previous = interactionMode
            pendingInteractionMode = nil
            interactionMode = .interactive
            surface.resetHover()
            setPanelIgnoresMouseEvents(false)
            panel.alphaValue = 1
            let wasHiddenForDodge = temporarilyHiddenForDodge
            temporarilyHiddenForDodge = false
            dodgeArea = nil
            let hadDodge = dodgeOrigin != nil
            dodgeOrigin = nil
            if !text.isEmpty && !reveal.visible.isEmpty {
                if (hadDodge || wasHiddenForDodge), let screen = activeScreen() {
                    cancelPanelAnimation()
                    let circleAvoid: [CGRect] = (!userPlaced ? circleAvoidanceRect.map { [$0.insetBy(dx: -12, dy: -12)] } : nil) ?? []
                    let restoreAnchor = (!userPlaced ? circleDodgeOrigin : nil) ?? anchor
                    let restoreAvoid = circleAvoid + obstacles
                    var rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                                 anchor: restoreAnchor, avoiding: restoreAvoid)
                    if !userPlaced, restoreAvoid.contains(where: { rect.intersects($0) }) {
                        rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                                 anchor: nil, avoiding: restoreAvoid)
                        if !circleAvoid.isEmpty {
                            circleDodgeOrigin = CGPoint(x: rect.minX, y: rect.maxY)
                        }
                    }
                    let animatingBack = !wasHiddenForDodge && panel.frame != rect
                    if wasHiddenForDodge {
                        panel.setFrame(rect, display: true)
                    } else if animatingBack {
                        animatePanelFrame(to: rect)
                    }
                    if previous == .hidden || wasHiddenForDodge || !panel.isVisible {
                        let first = shownAt == 0
                        shownAt = DispatchTime.now().uptimeNanoseconds
                        panel.orderFrontRegardless()
                        setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
                        refreshTone(allowSample: true)
                        if first { markRead() }
                    } else if previous == .passThrough && !animatingBack {
                        refreshTone(allowSample: true)
                    }
                } else if previous == .hidden || !panel.isVisible {
                    let first = shownAt == 0
                    shownAt = DispatchTime.now().uptimeNanoseconds
                    panel.orderFrontRegardless()
                    setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
                    refreshTone(allowSample: true)
                    if first { markRead() }
                } else if previous == .passThrough {
                    refreshTone(allowSample: true)
                }
            }
        case .passThrough:
            if surface.dragging {
                pendingInteractionMode = .passThrough
                return
            }
            pendingInteractionMode = nil
            interactionMode = .passThrough
            surface.resetHover()
            surface.controls.isHidden = true
            setPanelIgnoresMouseEvents(true)
            panel.alphaValue = 0.90
            if wipe != nil {
                hide()
            } else if !temporarilyHiddenForDodge && !text.isEmpty && !reveal.visible.isEmpty && !panel.isVisible {
                panel.orderFrontRegardless()
                setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
            }
        case .hidden:
            pendingInteractionMode = nil
            interactionMode = .hidden
            surface.cancelDrag()
            surface.resetHover()
            surface.controls.isHidden = true
            setPanelIgnoresMouseEvents(true)
            panel.alphaValue = 1
            if wipe != nil { hide() } else { panel.orderOut(nil) }
        }
    }

    /// Temporary bridge until Application.swift switches to setInteractionMode(_:).
    func setInteraction(suspend: Bool) {
        setInteractionMode(suspend ? .hidden : .interactive)
    }

    func move(to corner: CGPoint, pointer: CGPoint? = nil) {
        guard !text.isEmpty else { return }
        let oldScreen = preferredScreen
        if let pointer, let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) {
            preferredScreen = screen
        }
        if !surface.dragging { surface.resetHover() }
        cancelPanelAnimation()
        userPlaced = true
        dodgeOrigin = nil
        dodgeArea = nil
        circleDodgeOrigin = nil
        temporarilyHiddenForDodge = false
        guard let screen = activeScreen() else { return }
        let rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                     anchor: corner, avoiding: [])
        anchor = CGPoint(x: rect.minX, y: rect.maxY)
        if oldScreen == screen && rect.size == panel.frame.size {
            panel.setFrameOrigin(rect.origin)
        } else {
            layout()
        }
        refreshTone(fallback: oldScreen == preferredScreen ? nil : .white)
    }

    private func applyAnimatedMove(to rect: CGRect, on screen: NSScreen) -> ReplyMoveOutcome {
        let before = panel.frame
        preferredScreen = screen
        userPlaced = true
        anchor = CGPoint(x: rect.minX, y: rect.maxY)
        if interactionMode == .passThrough, let dodgeArea, rect.intersects(dodgeArea) {
            panel.setFrame(rect, display: false)
            temporarilyHiddenForDodge = true
            dodgeOrigin = nil
            cancelPanelAnimation()
            panel.orderOut(nil)
        } else {
            let wasHiddenForDodge = temporarilyHiddenForDodge
            dodgeOrigin = nil
            dodgeArea = nil
            circleDodgeOrigin = nil
            temporarilyHiddenForDodge = false
            if wasHiddenForDodge && interactionMode != .hidden && !panel.isVisible {
                panel.orderFrontRegardless()
                setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
            }
            animatePanelFrame(to: rect)
        }
        return before.origin == rect.origin ? .edgeClamped : .moved
    }

    @discardableResult
    func moveToScreenPoint(_ appKitTopLeft: CGPoint) -> ReplyMoveOutcome {
        guard messageID != nil, panel.isVisible || interactionMode != .interactive || temporarilyHiddenForDodge,
              !text.isEmpty, let screen = activeScreen() else { return .unavailable }
        surface.resetHover()
        let rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                     anchor: appKitTopLeft, avoiding: [])
        return applyAnimatedMove(to: rect, on: screen)
    }

    @discardableResult
    func moveToAnchor(_ position: ReplyAnchorPosition, avoiding other: CGRect? = nil) -> ReplyMoveOutcome {
        guard messageID != nil, panel.isVisible || interactionMode != .interactive || temporarilyHiddenForDodge,
              !text.isEmpty, let screen = activeScreen() else { return .unavailable }
        surface.resetHover()
        let safe = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let w = min(panel.frame.width, safe.width), h = min(panel.frame.height, safe.height)
        let corner: CGPoint
        switch position {
        case .topLeft: corner = CGPoint(x: safe.minX, y: safe.maxY)
        case .topRight: corner = CGPoint(x: safe.maxX - w, y: safe.maxY)
        case .bottomLeft: corner = CGPoint(x: safe.minX, y: safe.minY + h)
        case .bottomRight: corner = CGPoint(x: safe.maxX - w, y: safe.minY + h)
        case .left: corner = CGPoint(x: safe.minX, y: safe.midY + h / 2)
        case .right: corner = CGPoint(x: safe.maxX - w, y: safe.midY + h / 2)
        case .top: corner = CGPoint(x: safe.midX - w / 2, y: safe.maxY)
        case .bottom: corner = CGPoint(x: safe.midX - w / 2, y: safe.minY + h)
        case .center: corner = CGPoint(x: safe.midX - w / 2, y: safe.midY + h / 2)
        }
        var rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                     anchor: corner, avoiding: [])
        if let other, rect.intersects(other) {
            let candidates = [
                CGPoint(x: rect.minX, y: other.minY - 8),
                CGPoint(x: rect.minX, y: other.maxY + 8 + h),
                CGPoint(x: other.minX - w - 8, y: rect.maxY),
                CGPoint(x: other.maxX + 8, y: rect.maxY)
            ].map { ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame, anchor: $0, avoiding: []) }
             .filter { !$0.intersects(other) }
            if let clear = candidates.min(by: {
                hypot($0.midX - rect.midX, $0.midY - rect.midY) < hypot($1.midX - rect.midX, $1.midY - rect.midY)
            }) {
                rect = clear
            }
        }
        return applyAnimatedMove(to: rect, on: screen)
    }

    @discardableResult
    func nudgeOutcome(by step: ReplyAdjustment.Step, avoiding other: CGRect? = nil) -> ReplyMoveOutcome {
        guard messageID != nil, panel.isVisible || interactionMode != .interactive || temporarilyHiddenForDodge,
              !text.isEmpty, let screen = activeScreen() else { return .unavailable }
        surface.resetHover()
        let offset = step.offset(in: screen.visibleFrame)
        let before = panel.frame
        let targetCorner = CGPoint(x: before.minX + offset.width, y: before.maxY + offset.height)
        var rect = ReplyLayout.frame(size: panel.frame.size, screen: screen.visibleFrame,
                                     anchor: targetCorner, avoiding: [])
        if let other, rect.intersects(other),
           let shifted = ReplyLayout.nonOverlappingFrame(
               size: panel.frame.size,
               screen: screen.visibleFrame,
               avoiding: [other],
               preferredNear: rect,
               beside: other
           ),
           (offset.width == 0 || (shifted.minX - before.minX) * offset.width >= 0),
           (offset.height == 0 || (shifted.maxY - before.maxY) * offset.height >= 0) {
            rect = shifted
        }
        return applyAnimatedMove(to: rect, on: screen)
    }

    @discardableResult
    func nudge(by step: ReplyAdjustment.Step, avoiding other: CGRect? = nil) -> Bool {
        nudgeOutcome(by: step, avoiding: other) == .moved
    }

    @discardableResult
    func nudge(_ step: ReplyAdjustment.Step, id: UInt64) -> Bool {
        // Visibility at voice onset is checked by Session. An input action may
        // have temporarily ordered this same panel out while ASR was finishing.
        guard id == messageID else { return false }
        return nudgeOutcome(by: step) == .moved
    }

    @discardableResult
    func setSize(_ target: ReplyLayout.Size, beside other: CGRect? = nil) -> Bool {
        guard size != target else { return false }
        size = target
        if !text.isEmpty && !reveal.visible.isEmpty {
            layout(animated: true, beside: other)
            markRead()
        }
        onSizeChanged?(target)
        return true
    }

    @discardableResult
    func resize(by delta: Int, beside other: CGRect? = nil) -> Bool {
        setSize(size.stepped(delta), beside: other)
    }

    @discardableResult
    func resetSize(beside other: CGRect? = nil) -> Bool {
        setSize(.regular, beside: other)
    }

    func setAvoidanceRect(_ rect: CGRect?, beside other: CGRect? = nil) {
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
        circleAvoidanceRect = normalized
        // Manual user anchors and active drags always take priority over circle avoidance.
        guard !userPlaced, !surface.dragging, dodgeArea == nil,
              messageID != nil, !text.isEmpty, !reveal.visible.isEmpty,
              let screen = activeScreen() else { return }
        let visible = screen.visibleFrame
        guard let targetRect = normalized else {
            guard circleDodgeOrigin != nil else { return }
            circleDodgeOrigin = nil
            let restored = ReplyLayout.frame(
                size: panel.frame.size,
                screen: visible,
                anchor: anchor,
                avoiding: obstacles + [other].compactMap { $0 }
            )
            animatePanelFrame(to: restored)
            return
        }
        let expanded = targetRect.insetBy(dx: -12, dy: -12)
        let current = layoutFrame ?? panel.frame
        if !current.intersects(expanded) {
            return
        }
        surface.resetHover()
        let otherAvoid = [other].compactMap { $0 }
        let fullAvoid = [expanded] + obstacles + otherAvoid
        let relaxedAvoid = [expanded] + otherAvoid
        let chosen: CGRect?
        if let strict = ReplyLayout.nonOverlappingFrame(
            size: panel.frame.size,
            screen: visible,
            avoiding: fullAvoid,
            preferredNear: current,
            beside: other
        ) {
            chosen = strict
        } else if let relaxed = ReplyLayout.nonOverlappingFrame(
            size: panel.frame.size,
            screen: visible,
            avoiding: relaxedAvoid,
            preferredNear: current,
            beside: other
        ) {
            chosen = relaxed
        } else {
            let fallback = ReplyLayout.frame(
                size: panel.frame.size,
                screen: visible,
                anchor: nil,
                avoiding: relaxedAvoid
            )
            func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
                let cut = a.intersection(b)
                return cut.isNull ? 0 : cut.width * cut.height
            }
            chosen = overlapArea(fallback, expanded) < overlapArea(current, expanded) ? fallback : nil
        }
        if let shifted = chosen {
            let nextOrigin = CGPoint(x: shifted.minX, y: shifted.maxY)
            if circleDodgeOrigin != nextOrigin {
                circleDodgeOrigin = nextOrigin
                animatePanelFrame(to: shifted)
            }
        }
    }

    func avoid(_ area: CGRect, beside other: CGRect? = nil) {
        // Manual drag always takes priority over automatic dodging.
        guard !surface.dragging, messageID != nil, !text.isEmpty, !reveal.visible.isEmpty,
              let screen = activeScreen() else { return }
        let visible = screen.visibleFrame
        if temporarilyHiddenForDodge {
            let anchorRect = ReplyLayout.frame(size: panel.frame.size, screen: visible, anchor: anchor, avoiding: [])
            if !anchorRect.intersects(area),
               other.map({ !anchorRect.intersects($0) }) != false,
               !obstacles.contains(where: { anchorRect.intersects($0) }) {
                temporarilyHiddenForDodge = false
                dodgeOrigin = nil
                dodgeArea = nil
                panel.setFrame(anchorRect, display: true)
                if interactionMode != .hidden {
                    panel.orderFrontRegardless()
                    setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
                }
                refreshTone()
                return
            }
        } else if let current = layoutFrame, !current.intersects(area) {
            if dodgeOrigin != nil { dodgeArea = area }
            return
        }

        surface.resetHover()
        let allAvoid = obstacles + [area] + [other].compactMap { $0 }
        let preferred = layoutFrame ?? panel.frame
        if let rect = ReplyLayout.nonOverlappingFrame(
            size: panel.frame.size,
            screen: visible,
            avoiding: allAvoid,
            preferredNear: preferred,
            beside: other
        ) {
            let nextOrigin = CGPoint(x: rect.minX, y: rect.maxY)
            let wasHidden = temporarilyHiddenForDodge
            temporarilyHiddenForDodge = false
            dodgeArea = area
            if wasHidden {
                dodgeOrigin = nextOrigin
                panel.setFrame(rect, display: true)
                if interactionMode != .hidden {
                    panel.orderFrontRegardless()
                    setPanelIgnoresMouseEvents(panel.ignoresMouseEvents)
                }
                refreshTone()
            } else if dodgeOrigin != nextOrigin {
                dodgeOrigin = nextOrigin
                animatePanelFrame(to: rect)
            }
        } else {
            dodgeArea = area
            dodgeOrigin = nil
            temporarilyHiddenForDodge = true
            cancelPanelAnimation()
            panel.orderOut(nil)
        }
    }

    func screensChanged() {
        guard !text.isEmpty else { return }
        surface.resetHover()
        preferredScreen = panel.screen ?? NSScreen.main
        obstacles.removeAll()
        dodgeOrigin = nil
        dodgeArea = nil
        circleDodgeOrigin = nil
        temporarilyHiddenForDodge = false
        layout()
        refreshTone(fallback: .white)
    }

    @objc private func dismiss() {
        guard let id = messageID, (close.pressedID ?? id) == id else { return }
        retire()
        onClose?(id)
    }

    private func layout(resetScroll: Bool = false, followTail: Bool = true,
                        animated: Bool = false, beside other: CGRect? = nil) {
        guard !reveal.visible.isEmpty, let screen = activeScreen() else { return }
        let visible = screen.visibleFrame
        let scale = size.scale
        let padX = (14 * scale).rounded()
        let padY = (5 * scale).rounded()
        let top: CGFloat = 27
        let left: CGFloat = 7
        let tail = ceil(28 * scale)
        let limit = max(40, min(size.width, visible.width - 2 * padX - tail - left - 20))
        let body = surface.body, scroll = surface.scroll
        // Once the reader scrolls up, incoming words must not move the line
        // they are looking at. Scrolling back to the bottom resumes following.
        let oldOffset = max(0, scroll.documentVisibleRect.minY)
        let atBottom = scroll.documentVisibleRect.maxY >= body.frame.height - 1
        let shouldPreserveAnchor = !resetScroll && !(followTail && atBottom) && oldOffset > 0
        let scrollAnchor = shouldPreserveAnchor ? body.topVisibleCharacterAnchor(forOffset: oldOffset) : nil
        surface.beginLayout()
        let (measured, last) = body.typeset(reveal.visible, limit: limit, font: size.font, ink: tone.ink)
        let viewport = max(1, min(measured.height, floor((visible.height - top - 2 * padY) * 0.65)))
        let card = CGRect(x: left, y: top, width: measured.width + 2 * padX, height: viewport + 2 * padY)
        let dimensions = CGSize(width: card.maxX + tail, height: card.maxY + 7)
        let activeAnchor = dodgeOrigin ?? circleDodgeOrigin ?? anchor
        let circleAvoid: [CGRect] = (!userPlaced ? circleAvoidanceRect.map { [$0.insetBy(dx: -12, dy: -12)] } : nil) ?? []
        let staticAvoid = obstacles + circleAvoid + [other].compactMap { $0 }
        let activeAvoid = (dodgeArea.map { [$0] } ?? []) + staticAvoid
        var rect = ReplyLayout.frame(size: dimensions, screen: visible, anchor: activeAnchor, avoiding: activeAvoid)
        if !userPlaced, dodgeOrigin == nil, staticAvoid.contains(where: { rect.intersects($0) }) {
            rect = ReplyLayout.frame(size: dimensions, screen: visible, anchor: nil, avoiding: activeAvoid)
            if !circleAvoid.isEmpty {
                circleDodgeOrigin = CGPoint(x: rect.minX, y: rect.maxY)
            }
        }
        if let other, rect.intersects(other),
           let shifted = ReplyLayout.nonOverlappingFrame(
               size: dimensions,
               screen: visible,
               avoiding: activeAvoid,
               preferredNear: rect,
               beside: other
           ) {
            rect = shifted
        }
        if let dodgeArea, !surface.dragging, !temporarilyHiddenForDodge, rect.intersects(dodgeArea) {
            if let dodged = ReplyLayout.nonOverlappingFrame(
                size: dimensions,
                screen: visible,
                avoiding: activeAvoid,
                preferredNear: rect,
                beside: other
            ) {
                rect = dodged
                dodgeOrigin = CGPoint(x: rect.minX, y: rect.maxY)
            } else {
                dodgeOrigin = nil
                temporarilyHiddenForDodge = true
                cancelPanelAnimation()
                panel.orderOut(nil)
            }
        }
        if dodgeOrigin == nil && circleDodgeOrigin == nil {
            if !temporarilyHiddenForDodge || anchor == nil {
                anchor = CGPoint(x: rect.minX, y: rect.maxY)
            }
        } else if dodgeOrigin != nil {
            dodgeOrigin = CGPoint(x: rect.minX, y: rect.maxY)
        } else {
            circleDodgeOrigin = CGPoint(x: rect.minX, y: rect.maxY)
        }
        surface.frame = CGRect(origin: .zero, size: rect.size)
        surface.controls.frame = CGRect(x: 0, y: 1, width: 20, height: 20)
        scroll.frame = CGRect(x: left + padX, y: top + padY, width: measured.width, height: viewport)
        body.frame = CGRect(origin: .zero, size: measured)
        let bottom = max(0, measured.height - viewport)
        let offset: CGFloat
        if resetScroll {
            offset = followTail ? bottom : 0
        } else if followTail && atBottom {
            offset = bottom
        } else if let scrollAnchor,
                  let anchored = body.scrollOffset(forCharacterAnchor: scrollAnchor.charIndex, dy: scrollAnchor.dy) {
            offset = min(max(0, anchored), bottom)
        } else {
            offset = min(oldOffset, bottom)
        }
        scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scroll.reflectScrolledClipView(scroll.contentView)
        surface.paint(card: card, last: last, scale: scale)
        if animated && !temporarilyHiddenForDodge {
            if panel.frame != rect {
                animatePanelFrame(to: rect)
            } else {
                refreshTone()
            }
        } else if panel.frame != rect {
            cancelPanelAnimation()
            panel.setFrame(rect, display: false)
        }
    }
}
