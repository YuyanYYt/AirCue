import Foundation
import CoreGraphics

typealias VisualLine = VisualSearch.Line

/// Per-frame, best-effort local geometry. The operator supplies the label and
/// coordinates together. No secondary model request or wait for OCR is allowed.
@MainActor
final class ClickAlignment {
    private(set) var lines: [VisualSearch.Line]?
    private var scan: Task<Void, Never>?
    var onLinesReady: (@Sendable ([VisualLine]) -> Void)?

    /// Synchronous, non-blocking read of already-finished OCR lines; returns `nil` if
    /// OCR is still running, was cancelled, or returned no lines.
    var completedLines: [VisualLine]? {
        guard let lines, !lines.isEmpty else { return nil }
        return lines
    }

    init(frame: Observation, onLinesReady: (@Sendable ([VisualLine]) -> Void)? = nil) {
        self.onLinesReady = onLinesReady
        let region = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !frame.limitedSharing, !frame.ax.secure, !region.isEmpty else { return }
        scan = Task { @MainActor [weak self] in
            let result = await VisualSearch.lines(in: frame, region: region, timeout: 1200)
            guard !Task.isCancelled, let self else { return }
            self.lines = result
            if !result.isEmpty {
                self.onLinesReady?(result)
            }
        }
    }

    func stop() {
        scan?.cancel()
        scan = nil
        onLinesReady = nil
    }

    enum Result: Equatable {
        case original, corrected(Action), ambiguous
    }

    static func resolve(_ action: Action, label: String?, in frame: Observation,
                        lines: [VisualSearch.Line]?) -> Result {
        guard action.isVisualTap, !frame.ax.secure, !frame.limitedSharing,
              let label, !label.trimmed.isEmpty, let point = action.point?.global(in: frame.bounds)
        else { return .original }
        let viewport = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard viewport.contains(point) else { return .original }
        let controls = frame.ax.items.filter { !$0.windowControl && ($0.canPress || $0.isEditableInput) }
        if controls.contains(where: { $0.frame.contains(point) && ($0.isEditableInput || $0.frame.height <= viewport.height / 4) }) {
            return .original
        }
        // Compare visible labels, never interpret the user's words locally.
        func key(_ value: String) -> String {
            value.precomposedStringWithCanonicalMapping.lowercased()
                .filter { !$0.isWhitespace }.trimmingCharacters(in: .symbols)
        }
        let wanted = key(label)
        guard !wanted.isEmpty else { return .original }
        func nearby(_ rect: CGRect) -> Bool {
            viewport.contains(rect.center) && rect.height <= viewport.height / 4 &&
            abs(rect.midX - point.x) <= viewport.width / 6 && abs(rect.midY - point.y) <= viewport.height / 6
        }
        let native = controls.filter { nearby($0.frame) && key($0.label) == wanted }.map(\.frame)
        // Vision scores a whole line, including icons and punctuation. For a
        // longer exact match there is more evidence than for a short label.
        let threshold: Float = wanted.count >= 4 ? 0.3 : 0.5
        let detected = lines ?? []
        let matches = native.isEmpty ? detected.filter {
            $0.confidence >= threshold && nearby($0.rect) && key($0.value) == wanted &&
                VisualSearch.verifyCachedLinePatch($0, in: frame)
        }.map(\.rect) : native
        if matches.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) { return .original }
        let rect: CGRect
        if matches.count == 1 {
            rect = matches[0]
        } else if matches.count > 1 {
            let ranked = matches
                .map { (rect: $0, dist: hypot($0.midX - point.x, $0.midY - point.y)) }
                .sorted { $0.dist < $1.dist }
            guard let best = ranked.first, ranked.count >= 2 else { return .original }
            let second = ranked[1]
            // Snap to nearest match only when unambiguously close to model's point;
            // otherwise trust the 1568px VLM coordinates (.original) instead of aborting via .ambiguous.
            guard best.dist <= 24.0, (second.dist - best.dist) >= 12.0 else {
                return .original
            }
            rect = best.rect
        } else {
            return .original
        }
        let unit = UnitPoint(rect.center, in: frame.bounds)
        let final = unit.global(in: frame.bounds)
        guard rect.contains(final), viewport.contains(final),
              !frame.ax.items.contains(where: { $0.windowControl && $0.frame.contains(final) }) else { return .original }
        var corrected = action
        corrected.x = unit.x
        corrected.y = unit.y
        return .corrected(corrected)
    }

    static func sameTarget(_ before: Observation, _ after: Observation, action: Action) -> Bool {
        guard before.pid == after.pid, before.windowID == after.windowID, before.bundle == after.bundle,
              before.ax.windowTitle == after.ax.windowTitle,
              before.effectiveWindowBounds.close(to: after.effectiveWindowBounds, tolerance: 1),
              let point = action.point?.global(in: before.bounds) else { return false }
        return before.stableControlPoint(point, comparedTo: after)
    }
}
