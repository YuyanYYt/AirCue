import AppKit
import CoreGraphics
import Foundation

enum BackdropSafetyVerdict: Equatable, Sendable {
    case displaySafe
    case roiOnlySafe(CGRect)
    case blocked
}

enum VisibleWindowPrivacySweep {
    static let notificationCenterBundles: Set<String> = [
        "com.apple.notificationcenterui",
        "com.apple.UserNotificationCenter"
    ]

    private static let notificationCenterBundlesLower: Set<String> = Set(
        notificationCenterBundles.map { $0.lowercased() }
    )

    private static let permanentMenuBarBundles: Set<String> = [
        "com.apple.controlcenter",
        "com.apple.systemuiserver",
        "com.apple.spotlight"
    ]

    private static let permanentMenuBarOwners: Set<String> = [
        "control center",
        "controlcenter",
        "systemuiserver",
        "spotlight"
    ]

    private static let statusOverlayFragments: [String] = [
        "spotlight",
        "controlcenter",
        "systemuiserver",
        "screencaptureui",
        "loginwindow",
        "screensaver"
    ]

    private struct RectilinearSubtraction {
        let rects: [CGRect]
        let overflowed: Bool
    }

    private static func subtractRectilinear(
        of target: CGRect,
        behind occluders: [CGRect],
        maxRects: Int
    ) -> RectilinearSubtraction {
        guard isValidNonEmptyRect(target) else {
            return RectilinearSubtraction(rects: [], overflowed: false)
        }
        guard maxRects > 0 else {
            return RectilinearSubtraction(rects: [], overflowed: true)
        }
        var pieces: [CGRect] = [target]
        var overflowed = false

        for occ in occluders {
            guard !pieces.isEmpty else { break }
            guard isValidNonEmptyRect(occ) else { continue }
            var nextPieces = [CGRect]()
            nextPieces.reserveCapacity(min(maxRects, pieces.count + 4))

            for (idx, piece) in pieces.enumerated() {
                let inter = piece.intersection(occ)
                if inter.isNull || inter.isEmpty || inter.width <= 0 || inter.height <= 0 {
                    nextPieces.append(piece)
                    continue
                }
                var strips = [CGRect]()
                strips.reserveCapacity(4)
                if inter.minY > piece.minY {
                    let top = CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: inter.minY - piece.minY)
                    if top.width > 0 && top.height > 0 { strips.append(top) }
                }
                if inter.maxY < piece.maxY {
                    let bottom = CGRect(x: piece.minX, y: inter.maxY, width: piece.width, height: piece.maxY - inter.maxY)
                    if bottom.width > 0 && bottom.height > 0 { strips.append(bottom) }
                }
                if inter.minX > piece.minX {
                    let left = CGRect(x: piece.minX, y: inter.minY, width: inter.minX - piece.minX, height: inter.height)
                    if left.width > 0 && left.height > 0 { strips.append(left) }
                }
                if inter.maxX < piece.maxX {
                    let right = CGRect(x: inter.maxX, y: inter.minY, width: piece.maxX - inter.maxX, height: inter.height)
                    if right.width > 0 && right.height > 0 { strips.append(right) }
                }

                let remainingTail = pieces.count - idx - 1
                if nextPieces.count + strips.count + remainingTail > maxRects {
                    overflowed = true
                    if nextPieces.count + 1 + remainingTail <= maxRects {
                        nextPieces.append(piece)
                    } else {
                        let capacity = max(0, maxRects - nextPieces.count)
                        if capacity > 0 {
                            nextPieces.append(contentsOf: pieces[idx..<min(pieces.count, idx + capacity)])
                        }
                        return RectilinearSubtraction(rects: Array(nextPieces.prefix(maxRects)), overflowed: true)
                    }
                } else {
                    nextPieces.append(contentsOf: strips)
                }
            }
            pieces = nextPieces
        }
        return RectilinearSubtraction(rects: Array(pieces.prefix(maxRects)), overflowed: overflowed)
    }

    private static func isExposedRects(_ rects: [CGRect], overflowed: Bool) -> Bool {
        if overflowed { return true }
        guard !rects.isEmpty else { return false }
        if rects.contains(where: {
            ($0.width >= 16 && $0.height >= 12)
                || ($0.width >= 12 && $0.height >= 16)
                || ($0.width >= 6 && $0.height >= 6 && ($0.width * $0.height) >= 220)
        }) {
            return true
        }
        guard rects.count > 1 else { return false }
        let totalArea = rects.reduce(CGFloat.zero) { $0 + ($1.width * $1.height) }
        guard totalArea >= 192 else { return false }

        var visited = [Bool](repeating: false, count: rects.count)
        let eps: CGFloat = 0.01
        for start in 0..<rects.count where !visited[start] {
            visited[start] = true
            var comp = [rects[start]]
            var cursor = 0
            while cursor < comp.count {
                let a = comp[cursor]
                cursor += 1
                for j in 0..<rects.count where !visited[j] {
                    let b = rects[j]
                    if a.minX <= b.maxX + eps && b.minX <= a.maxX + eps &&
                        a.minY <= b.maxY + 0.01 && b.minY <= a.maxY + eps {
                        visited[j] = true
                        comp.append(b)
                    }
                }
            }
            guard comp.count > 1 else { continue }
            let compArea = comp.reduce(CGFloat.zero) { $0 + ($1.width * $1.height) }
            guard compArea >= 192 else { continue }
            if unionContainsBox(comp, minWidth: 16, minHeight: 12)
                || unionContainsBox(comp, minWidth: 12, minHeight: 16) {
                return true
            }
        }
        return false
    }

    private static func unionContainsBox(
        _ rects: [CGRect],
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> Bool {
        var minX = CGFloat.infinity
        var minY = CGFloat.infinity
        var maxX = -CGFloat.infinity
        var maxY = -CGFloat.infinity
        var rawXs = [CGFloat]()
        var rawYs = [CGFloat]()
        rawXs.reserveCapacity(rects.count * 2)
        rawYs.reserveCapacity(rects.count * 2)
        for r in rects {
            minX = min(minX, r.minX)
            minY = min(minY, r.minY)
            maxX = max(maxX, r.maxX)
            maxY = max(maxY, r.maxY)
            rawXs.append(r.minX)
            rawXs.append(r.maxX)
            rawYs.append(r.minY)
            rawYs.append(r.maxY)
        }
        let eps: CGFloat = 1e-4
        guard (maxX - minX) + eps >= minWidth, (maxY - minY) + eps >= minHeight else {
            return false
        }

        func uniqueCoords(_ sortedRaw: [CGFloat]) -> [CGFloat] {
            var out = [CGFloat]()
            out.reserveCapacity(sortedRaw.count)
            for v in sortedRaw {
                if out.last == v { continue }
                out.append(v)
            }
            return out
        }

        let xs = uniqueCoords(rawXs.sorted())
        let ys = uniqueCoords(rawYs.sorted())
        guard xs.count >= 2, ys.count >= 2 else { return false }
        let nx = xs.count - 1
        let ny = ys.count - 1
        var grid = [Bool](repeating: false, count: nx * ny)

        func lowerBound(_ arr: [CGFloat], _ target: CGFloat) -> Int {
            var lo = 0
            var hi = arr.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if arr[mid] < target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return lo
        }

        for r in rects {
            let x0 = lowerBound(xs, r.minX)
            let x1 = min(nx, lowerBound(xs, r.maxX))
            let y0 = lowerBound(ys, r.minY)
            let y1 = min(ny, lowerBound(ys, r.maxY))
            guard x0 < x1, y0 < y1 else { continue }
            for row in y0..<y1 {
                let offset = row * nx
                for col in x0..<x1 {
                    grid[offset + col] = true
                }
            }
        }

        for j0 in 0..<ny {
            guard (ys[ny] - ys[j0]) + eps >= minHeight else { break }
            var j1 = j0 + 1
            while j1 <= ny && (ys[j1] - ys[j0]) + eps < minHeight {
                j1 += 1
            }
            guard j1 <= ny else { break }
            var runWidth: CGFloat = 0
            for col in 0..<nx {
                var covered = true
                for row in j0..<j1 {
                    if !grid[row * nx + col] {
                        covered = false
                        break
                    }
                }
                if covered {
                    runWidth += (xs[col + 1] - xs[col])
                    if runWidth + eps >= minWidth {
                        return true
                    }
                } else {
                    runWidth = 0
                }
            }
        }
        return false
    }

    /// Pure front-to-back exact rectilinear occlusion subtraction helper (unit-testable!).
    /// `occluders` must already be filtered to eligible opaque Layer-0 windows and inset by corner radius.
    static func uncoveredRects(of target: CGRect, behind occluders: [CGRect], maxRects: Int = 64) -> [CGRect] {
        let result = subtractRectilinear(of: target, behind: occluders, maxRects: maxRects)
        return result.overflowed ? [target] : result.rects
    }

    /// Has meaningful uncovered area (`width >= 16 && height >= 12` or `12×16` or strip/union exposure, or overflow fail-closed).
    static func isVisiblyExposed(_ target: CGRect, behind occluders: [CGRect]) -> Bool {
        let result = subtractRectilinear(of: target, behind: occluders, maxRects: 64)
        return isExposedRects(result.rects, overflowed: result.overflowed)
    }

    /// 2-Tier local-only 40x25 luminance contrast safety check (for ReplyBackdrop).
    /// Blocks on unoccluded sharingState==0, system auth bundles, vault bundles, private browser windows.
    /// Does NOT block pure local 40x25 luminance on generic non-vault doc titles like "API 密钥".
    static func evaluateBackdropContrast(
        ownPID: pid_t,
        displayBounds: CGRect,
        sampleRect: CGRect,
        frontmostWindowContext: (pid: pid_t, title: String)? = nil
    ) -> BackdropSafetyVerdict {
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            guard isValidNonEmptyRect(displayBounds) else { return .blocked }
            return AudioInputGuard.shared.isScreenLocked ? .blocked : .displaySafe
        }
        guard !PrivacySurfacePolicy.isEphemeralOnly(bundle: "", windowTitle: "", checkLiveSecureInput: true),
              !AudioInputGuard.shared.isScreenLocked,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return .blocked
        }
        return evaluateBackdropContrast(
            rows: rows,
            ownPID: ownPID,
            displayBounds: displayBounds,
            sampleRect: sampleRect,
            frontmostWindowContext: frontmostWindowContext
        )
    }

    /// Strict cloud-video display safety check (for Track B continuous SCStream WebRTC).
    /// Blocks on ANY unoccluded sensitive window (PrivacySurfacePolicy.isEphemeralOnly, sharingState==0,
    /// system auth, vault, private browser, or non-excluded status/notification overlay) with exposed area.
    static func isContinuousVideoDisplaySafe(
        ownPID: pid_t,
        displayBounds: CGRect,
        excludingNotificationBundles: Bool = true,
        frontmostWindowContext: (pid: pid_t, title: String)? = nil
    ) -> Bool {
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            guard isValidNonEmptyRect(displayBounds) else { return false }
            return !AudioInputGuard.shared.isScreenLocked
        }
        guard !PrivacySurfacePolicy.isEphemeralOnly(bundle: "", windowTitle: "", checkLiveSecureInput: true),
              !AudioInputGuard.shared.isScreenLocked,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return isContinuousVideoDisplaySafe(
            rows: rows,
            ownPID: ownPID,
            displayBounds: displayBounds,
            excludingNotificationBundles: excludingNotificationBundles,
            frontmostWindowContext: frontmostWindowContext
        )
    }

    // MARK: - Deterministic Sweep Core (Testable with Synthetic Window Lists)

    private enum SweepMode {
        case contrast
        case continuousVideo(excludingNotificationBundles: Bool)
    }

    static func evaluateBackdropContrast(
        rows: [[String: Any]],
        ownPID: pid_t,
        displayBounds: CGRect,
        sampleRect: CGRect,
        frontmostWindowContext: (pid: pid_t, title: String)? = nil,
        appLookup: ((pid_t) -> (bundle: String, isRegular: Bool)?)? = nil
    ) -> BackdropSafetyVerdict {
        guard isValidNonEmptyRect(displayBounds) else { return .blocked }
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            return AudioInputGuard.shared.isScreenLocked ? .blocked : .displaySafe
        }
        let hazards = collectUnoccludedHazards(
            rows: rows,
            ownPID: ownPID,
            displayBounds: displayBounds,
            mode: .contrast,
            frontmostWindowContext: frontmostWindowContext,
            appLookup: appLookup
        )
        if hazards.isEmpty {
            return .displaySafe
        }
        guard isValidNonEmptyRect(sampleRect) else { return .blocked }
        let roi = sampleRect.insetBy(dx: -24, dy: -24).intersection(displayBounds)
        guard isValidNonEmptyRect(roi), roi.width >= 80, roi.height >= 50 else {
            return .blocked
        }
        if hazards.contains(where: { $0.intersects(roi) }) {
            return .blocked
        }
        return .roiOnlySafe(roi)
    }

    static func isContinuousVideoDisplaySafe(
        rows: [[String: Any]],
        ownPID: pid_t,
        displayBounds: CGRect,
        excludingNotificationBundles: Bool = true,
        frontmostWindowContext: (pid: pid_t, title: String)? = nil,
        appLookup: ((pid_t) -> (bundle: String, isRegular: Bool)?)? = nil
    ) -> Bool {
        guard isValidNonEmptyRect(displayBounds) else { return false }
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            return !AudioInputGuard.shared.isScreenLocked
        }
        let hazards = collectUnoccludedHazards(
            rows: rows,
            ownPID: ownPID,
            displayBounds: displayBounds,
            mode: .continuousVideo(excludingNotificationBundles: excludingNotificationBundles),
            frontmostWindowContext: frontmostWindowContext,
            appLookup: appLookup
        )
        return hazards.isEmpty
    }

    private static func collectUnoccludedHazards(
        rows: [[String: Any]],
        ownPID: pid_t,
        displayBounds: CGRect,
        mode: SweepMode,
        frontmostWindowContext: (pid_t, String)?,
        appLookup: ((pid_t) -> (bundle: String, isRegular: Bool)?)?
    ) -> [CGRect] {
        var opaqueOccluders = [CGRect]()
        var opaqueRawClipped = [CGRect]()
        var unoccludedHazards = [CGRect]()
        var pidCache = [pid_t: (bundle: String, isRegular: Bool)]()
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))

        func resolveApp(_ pid: pid_t) -> (bundle: String, isRegular: Bool) {
            if let cached = pidCache[pid] { return cached }
            let info: (bundle: String, isRegular: Bool)
            if let appLookup, let custom = appLookup(pid) {
                info = custom
            } else if let app = NSRunningApplication(processIdentifier: pid) {
                info = (app.bundleIdentifier ?? "", app.activationPolicy == .regular)
            } else {
                info = ("", false)
            }
            pidCache[pid] = info
            return info
        }

        func appendExposedHazard(_ clipped: CGRect) {
            if opaqueRawClipped.contains(where: { $0.contains(clipped) }) {
                return
            }
            let exposure = subtractRectilinear(of: clipped, behind: opaqueOccluders, maxRects: 128)
            if isExposedRects(exposure.rects, overflowed: exposure.overflowed) {
                unoccludedHazards.append(contentsOf: exposure.overflowed ? [clipped] : exposure.rects)
            }
        }

        for row in rows {
            let layer = (row[kCGWindowLayer as String] as? Int) ?? -1
            guard layer >= 0 else { continue }
            let alpha = (row[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.01 else { continue }
            if (row[kCGWindowIsOnscreen as String] as? Bool) == false { continue }

            guard let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
                  let rawBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  isValidNonEmptyRect(rawBounds) else { continue }

            let clipped = rawBounds.intersection(displayBounds)
            guard isValidNonEmptyRect(clipped) else { continue }

            let pid = (row[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if pid == ownPID { continue }

            let sharingState = (row[kCGWindowSharingState as String] as? Int) ?? 1
            let windowTitle = (row[kCGWindowName as String] as? String ?? "").trimmed
            let ownerName = (row[kCGWindowOwnerName as String] as? String ?? "").trimmed

            if pid <= 0 {
                appendExposedHazard(clipped)
                continue
            }

            let appInfo = resolveApp(pid)
            let bundle = appInfo.bundle.trimmed
            let lowerBundle = bundle.lowercased()
            let lowerOwner = ownerName.lowercased()
            let lowerOwnerCompact = lowerOwner.filter { !$0.isWhitespace }
            let contextTitle: String = {
                guard let ctx = frontmostWindowContext, ctx.0 == pid else { return "" }
                return ctx.1.trimmed
            }()
            let hasSensitiveTitle = PrivacySurfacePolicy.isSensitiveTitle(windowTitle, bundle: bundle)
                || (!contextTitle.isEmpty && PrivacySurfacePolicy.isSensitiveTitle(contextTitle, bundle: bundle))

            let isNotificationBundle = notificationCenterBundlesLower.contains(lowerBundle)
                || (bundle.isEmpty && (lowerOwner == "notificationcenterui" || lowerOwner == "usernotificationcenter"))

            if case .continuousVideo(let excludingNotificationBundles) = mode,
               excludingNotificationBundles, isNotificationBundle {
                continue
            }

            let isBenignDock = (layer == dockLevel)
                && (lowerBundle == "com.apple.dock" || (bundle.isEmpty && lowerOwner == "dock"))
                && sharingState != 0
                && !hasSensitiveTitle

            let isBenignWindowServerChrome = (layer >= menuBarLevel)
                && bundle.isEmpty
                && (lowerOwner == "window server" || lowerOwner == "windowserver")
                && sharingState != 0
                && !hasSensitiveTitle

            let isPermanentMenuBarBundle = permanentMenuBarBundles.contains(lowerBundle)
                || (bundle.isEmpty && permanentMenuBarOwners.contains(lowerOwner))
            let isMenuBarIconBounds = rawBounds.minY >= displayBounds.minY - 4
                && rawBounds.minY <= displayBounds.minY + 4
                && rawBounds.height <= 44
                && rawBounds.maxY <= displayBounds.minY + 44
            let isBenignMenuBarStatusIcon = (layer == statusLevel)
                && isPermanentMenuBarBundle
                && isMenuBarIconBounds
                && sharingState != 0
                && !hasSensitiveTitle

            if isBenignDock || isBenignWindowServerChrome || isBenignMenuBarStatusIcon {
                continue
            }

            let isPrivateBrowser = PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: bundle, title: windowTitle)
                || (!contextTitle.isEmpty && PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: bundle, title: contextTitle))

            let isHazard: Bool
            switch mode {
            case .contrast:
                isHazard = sharingState == 0
                    || EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                    || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle)
                    || isPrivateBrowser
                    || (bundle.isEmpty && !ownerName.isEmpty && (
                        EpisodicFrameArchive.isProtectedVaultBundle(ownerName)
                        || PrivacySurfacePolicy.isProtectedSystemAuthBundle(ownerName)
                        || PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: "", title: ownerName)
                    ))
            case .continuousVideo(let excludingNotificationBundles):
                let isStatusOverlay = statusOverlayFragments.contains {
                    lowerBundle.contains($0) || lowerOwner.contains($0) || lowerOwnerCompact.contains($0)
                }
                isHazard = sharingState == 0
                    || (!excludingNotificationBundles && isNotificationBundle)
                    || isStatusOverlay
                    || hasSensitiveTitle
                    || isPrivateBrowser
                    || PrivacySurfacePolicy.isEphemeralOnly(
                        bundle: bundle,
                        windowTitle: windowTitle,
                        limitedSharing: sharingState == 0,
                        focusProtected: false,
                        checkLiveSecureInput: false
                    )
                    || (bundle.isEmpty && !ownerName.isEmpty && PrivacySurfacePolicy.isEphemeralOnly(
                        bundle: "",
                        windowTitle: ownerName,
                        limitedSharing: sharingState == 0,
                        focusProtected: false,
                        checkLiveSecureInput: false
                    ))
            }

            if isHazard {
                appendExposedHazard(clipped)
            }

            if layer == 0,
               alpha >= 0.999,
               sharingState != 0,
               appInfo.isRegular,
               !PrivacySurfacePolicy.isOrdinaryTerminalBundle(bundle) {
                if clipped.equalTo(displayBounds) || (clipped.width >= 28 && clipped.height >= 28) {
                    opaqueRawClipped.append(clipped)
                }
                if clipped.equalTo(displayBounds) {
                    opaqueOccluders.append(clipped)
                } else {
                    let verticalChamfer = clipped.insetBy(dx: 0, dy: 14)
                    if isValidNonEmptyRect(verticalChamfer) {
                        opaqueOccluders.append(verticalChamfer)
                    }
                    let horizontalChamfer = clipped.insetBy(dx: 14, dy: 0)
                    if isValidNonEmptyRect(horizontalChamfer) {
                        opaqueOccluders.append(horizontalChamfer)
                    }
                }
            }
        }
        return unoccludedHazards
    }

    private static func isValidNonEmptyRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isEmpty &&
        rect.width > 0 && rect.height > 0 &&
        rect.minX.isFinite && rect.minY.isFinite &&
        rect.maxX.isFinite && rect.maxY.isFinite
    }
}
