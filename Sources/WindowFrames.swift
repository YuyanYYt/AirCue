import Accelerate
import AppKit
import Carbon
import CoreMedia
import CoreGraphics
import Foundation
import ScreenCaptureKit
import VideoToolbox

struct DisplayScreenInfo: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let quartzBounds: CGRect
    let cocoaFrame: CGRect
    let visibleCocoaFrame: CGRect
    let scaleFactor: CGFloat
    let isMain: Bool
}

enum DisplayGeometry {
    static var primaryDisplayHeight: CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    static func activeDisplays() -> [DisplayScreenInfo] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            let mainID = CGMainDisplayID()
            let bounds = CGDisplayBounds(mainID)
            let cocoa = NSScreen.main?.frame ?? bounds
            let visible = NSScreen.main?.visibleFrame ?? cocoa
            let scale = NSScreen.main?.backingScaleFactor ?? 1.0
            return [DisplayScreenInfo(displayID: mainID, quartzBounds: bounds, cocoaFrame: cocoa, visibleCocoaFrame: visible, scaleFactor: scale, isMain: true)]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetActiveDisplayList(count, &ids, &actual) == .success else { return [] }
        let mainID = CGMainDisplayID()
        let screens = Thread.isMainThread ? NSScreen.screens : DispatchQueue.main.sync { NSScreen.screens }
        var screenByID = [CGDirectDisplayID: NSScreen]()
        for screen in screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                screenByID[CGDirectDisplayID(num.uint32Value)] = screen
            }
        }
        return ids.prefix(Int(actual)).map { id in
            let quartz = CGDisplayBounds(id)
            let screen = screenByID[id]
            let cocoa = screen?.frame ?? quartzToCocoa(rect: quartz)
            let visible = screen?.visibleFrame ?? cocoa
            let scale = screen?.backingScaleFactor ?? 1.0
            return DisplayScreenInfo(
                displayID: id,
                quartzBounds: quartz,
                cocoaFrame: cocoa,
                visibleCocoaFrame: visible,
                scaleFactor: scale,
                isMain: id == mainID
            )
        }
    }

    static func quartzToCocoa(point: CGPoint, primaryHeight: CGFloat = primaryDisplayHeight) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    static func cocoaToQuartz(point: CGPoint, primaryHeight: CGFloat = primaryDisplayHeight) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    static func quartzToCocoa(rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func cocoaToQuartz(rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func mapNormalized(x: UInt16, y: UInt16, in bounds: CGRect) -> CGPoint {
        CGPoint(x: cpt_map(x, bounds.minX, bounds.width), y: cpt_map(y, bounds.minY, bounds.height))
    }

    static func display(containingQuartzPoint point: CGPoint) -> DisplayScreenInfo? {
        let displays = activeDisplays()
        if let hit = displays.first(where: { $0.quartzBounds.contains(point) }) {
            return hit
        }
        return displays.first(where: { $0.isMain }) ?? displays.first
    }

    static func clampQuartzPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return point }
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX - 1),
            y: min(max(point.y, bounds.minY), bounds.maxY - 1)
        )
    }
}

/// Capture a single complete video frame when the screenshot service
/// cannot create a still. The filter never contains another application.
/// No microphone, sound output, recording file or long-lived stream.
private final class SingleFrameOutput:NSObject,SCStreamDelegate,SCStreamOutput,@unchecked Sendable {
    let frames:AsyncThrowingStream<CGImage,Error>
    private let continuation:AsyncThrowingStream<CGImage,Error>.Continuation
    override init() {
        let pipe=AsyncThrowingStream<CGImage,Error>.makeStream(bufferingPolicy:.bufferingOldest(1))
        frames=pipe.stream
        continuation=pipe.continuation
        super.init()
    }
    func abort(_ error:Error) {continuation.finish(throwing:error)}
    func stream(_ stream:SCStream,didStopWithError error:Error) {abort(error)}
    func stream(_ stream:SCStream,didOutputSampleBuffer buffer:CMSampleBuffer,of type:SCStreamOutputType) {
        guard type == .screen,buffer.isValid,
              let info=CMSampleBufferGetSampleAttachmentsArray(buffer,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]],
              let status=info.first?[.status] as? Int,status==SCFrameStatus.complete.rawValue,
              let pixels=buffer.imageBuffer else {return}
        var frame:CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels,options:nil,imageOut:&frame)==noErr,let frame else {return}
        continuation.yield(frame)
        continuation.finish()
    }
    private func start(_ stream:SCStream) {
        stream.startCapture { [weak self] error in
            if let error {self?.abort(error)}
        }
    }
    static func capture(_ filter:SCContentFilter,configuration:SCStreamConfiguration) async throws -> CGImage {
        try Task.checkCancellation()
        let output=SingleFrameOutput()
        configuration.pixelFormat=kCVPixelFormatType_32BGRA
        configuration.queueDepth=3
        configuration.minimumFrameInterval=CMTime(value:1,timescale:15)
        let stream=SCStream(filter:filter,configuration:configuration,delegate:output)
        try stream.addStreamOutput(output,type:.screen,sampleHandlerQueue:DispatchQueue(label:"com.aircue.mac.window-frame"))
        let timeout=Task {
            do {try await Task.sleep(for:.milliseconds(1100))}
            catch {return}
            output.abort(DiveError("目标窗口没有及时返回完整画面。"))
        }
        output.start(stream)
        defer {
            timeout.cancel()
            try? stream.removeStreamOutput(output,type:.screen)
            stream.stopCapture(completionHandler:nil)
        }
        for try await image in output.frames {
            try Task.checkCancellation()
            return image
        }
        try Task.checkCancellation()
        throw DiveError("系统未返回完整窗口画面。")
    }
}

enum WindowFrames {
    static func hasContent(_ sample:[UInt8])->Bool {
        guard sample.count > 20 else { return false }
        // Count both dark and light content so one black border around a
        // white sheet can't be mistaken for a rendered application.
        return sample.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            return cpt_has_content(base, buf.count)
        }
    }
    static func hasContent(luma320x200: [UInt8]) -> Bool {
        guard luma320x200.count == Picture.sampleWidth * Picture.sampleHeight else { return false }
        return hasContent(luma320x200)
    }
    /// Safety-fenced check for skipping redundant background `warmJPEG()` encoding on static screens.
    /// Returns `false` during caret verification because a `<0.5%` luma delta can hide a focused caret.
    static func canReuseWarmJPEG(
        previousLuma: [UInt8],
        currentLuma: [UInt8],
        isCaretVerificationActive: Bool
    ) -> Bool {
        guard !isCaretVerificationActive,
              !previousLuma.isEmpty,
              previousLuma.count == currentLuma.count else {
            return false
        }
        return Core.change(previousLuma, currentLuma) < 0.005
    }
    /// Scales a `CGImage` using `Accelerate` `vImageScale_ARGB8888` (`kvImageHighQualityResampling`)
    /// with zero-copy output buffer handoff, guaranteed cleanup on every error path, and `CGContext` fallback.
    static func scaleCGImageFast(
        _ image: CGImage,
        toWidth width: Int,
        height: Int,
        fallbackInterpolation: CGInterpolationQuality = .high
    ) -> CGImage? {
        guard image.width > 0, image.height > 0, width > 0, height > 0 else { return nil }
        let (rawRowBytes, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        guard !rowOverflow, !height.multipliedReportingOverflow(by: rawRowBytes).overflow else { return nil }
        if image.width == width && image.height == height {
            return image
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let scaledVImage: CGImage? = withExtendedLifetime(colorSpace) {
            var format = vImage_CGImageFormat(
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                colorSpace: Unmanaged.passUnretained(colorSpace),
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                ),
                version: 0,
                decode: nil,
                renderingIntent: .defaultIntent
            )
            var src = vImage_Buffer()
            defer {
                if let srcData = src.data {
                    free(srcData)
                }
            }
            guard vImageBuffer_InitWithCGImage(&src, &format, nil, image, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
                  src.data != nil else {
                return nil
            }

            var dst = vImage_Buffer()
            var dstTransferred = false
            defer {
                if !dstTransferred, let dstData = dst.data {
                    free(dstData)
                }
            }
            guard vImageBuffer_Init(
                &dst,
                vImagePixelCount(height),
                vImagePixelCount(width),
                32,
                vImage_Flags(kvImageNoFlags)
            ) == kvImageNoError, dst.data != nil else {
                return nil
            }

            guard vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else {
                return nil
            }

            var createError: vImage_Error = kvImageNoError
            guard let unmanaged = vImageCreateCGImageFromBuffer(
                &dst,
                &format,
                nil,
                nil,
                vImage_Flags(kvImageNoAllocate),
                &createError
            ), createError == kvImageNoError else {
                return nil
            }
            dstTransferred = true
            return unmanaged.takeRetainedValue()
        }
        if let scaledVImage {
            return scaledVImage
        }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = fallbackInterpolation
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
    static func usable(_ image:CGImage)->Bool {
        guard let sample=try? Picture.luma(image,width:192,height:120) else {return false}
        return hasContent(sample)
    }
    static func localCheck(_ request:String)->Bool {
        ["检测桌面采集","检查桌面采集","检测窗口采集","检查窗口采集","检测当前窗口","检查当前窗口采集"].contains(request.trimmed.trimmingCharacters(in:.punctuationCharacters))
    }
    static func ownApplications(in content:SCShareableContent) async -> [SCRunningApplication] {
        let ownPID=ProcessInfo.processInfo.processIdentifier
        let ownBundles=Set(["com.aircue.mac",Bundle.main.bundleIdentifier?.lowercased()].compactMap{$0}.filter{!$0.isEmpty})
        var candidates=content.applications+content.windows.compactMap(\.owningApplication)
        if !candidates.contains(where:{$0.processID==ownPID}), #available(macOS 14.4,*) {
            if let own=try? await SCShareableContent.currentProcess {
                candidates+=(own.applications+own.windows.compactMap(\.owningApplication)).filter{$0.processID==ownPID}
            }
        }
        var seen=Set<pid_t>()
        return candidates.filter { app in
            guard app.processID>0 else {return false}
            let match=app.processID==ownPID || ownBundles.contains(app.bundleIdentifier.lowercased())
            return match && seen.insert(app.processID).inserted
        }
    }
    /// Strips 1..N px trailing right/bottom black letterbox bands occasionally padded by
    /// `SCScreenshotManager.captureImage` when `displaySize` aspect differs slightly from `targetSize`,
    /// then rescales the active content via `scaleCGImageFast` (`vImageScale_ARGB8888`, `sRGB` `BGRA8888`)
    /// so `Picture.luma` stays on its zero-copy fast path.
    nonisolated static func stripBlackLetterboxIfNeeded(
        _ cg: CGImage,
        displaySize: CGSize,
        targetSize: CGSize
    ) -> CGImage {
        guard cg.width >= 8, cg.height >= 8,
              displaySize.width.isFinite, displaySize.height.isFinite,
              displaySize.width > 0, displaySize.height > 0,
              targetSize.width.isFinite, targetSize.height.isFinite,
              targetSize.width <= 32768, targetSize.height <= 32768 else {
            return cg
        }
        let dispW = Double(displaySize.width)
        let dispH = Double(displaySize.height)
        let scale = min(Double(cg.width) / dispW, Double(cg.height) / dispH)
        guard scale.isFinite, scale > 0 else { return cg }
        let activeW = min(cg.width, max(1, Int((dispW * scale).rounded())))
        let activeH = min(cg.height, max(1, Int((dispH * scale).rounded())))
        guard activeW < cg.width || activeH < cg.height else {
            return cg
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        func stripSamplesAreBlack(_ rect: CGRect) -> Bool {
            let sw = Int(rect.width)
            let sh = Int(rect.height)
            guard sw > 0, sh > 0 else { return true }
            if sw * sh <= 131_072, let strip = cg.cropping(to: rect) {
                var buf = [UInt8](repeating: 255, count: sw * sh * 4)
                let drew = buf.withUnsafeMutableBytes { raw -> Bool in
                    guard let base = raw.baseAddress,
                          let ctx = CGContext(
                              data: base,
                              width: sw,
                              height: sh,
                              bitsPerComponent: 8,
                              bytesPerRow: sw * 4,
                              space: cs,
                              bitmapInfo: bitmapInfo
                          ) else {
                        return false
                    }
                    ctx.interpolationQuality = .none
                    ctx.setBlendMode(.copy)
                    ctx.draw(strip, in: CGRect(x: 0, y: 0, width: sw, height: sh))
                    return true
                }
                guard drew else { return false }
                var ys = Array(stride(from: 0, to: sh, by: max(1, sh / 32)))
                if ys.last != sh - 1 { ys.append(sh - 1) }
                var xs = Array(stride(from: 0, to: sw, by: max(1, sw / 32)))
                if xs.last != sw - 1 { xs.append(sw - 1) }
                for y in ys {
                    let rowOff = y * sw * 4
                    for x in xs {
                        let off = rowOff + x * 4
                        if buf[off] > 4 || buf[off + 1] > 4 || buf[off + 2] > 4 {
                            return false
                        }
                    }
                }
                return true
            }
            var ys = Array(stride(from: 0, to: sh, by: max(1, sh / 16)))
            if ys.last != sh - 1 { ys.append(sh - 1) }
            var xs = Array(stride(from: 0, to: sw, by: max(1, sw / 16)))
            if xs.last != sw - 1 { xs.append(sw - 1) }
            var px = [UInt8](repeating: 255, count: 4)
            for y in ys {
                for x in xs {
                    let ptRect = CGRect(x: Int(rect.minX) + x, y: Int(rect.minY) + y, width: 1, height: 1)
                    guard let dot = cg.cropping(to: ptRect) else { return false }
                    let ok = px.withUnsafeMutableBytes { raw -> Bool in
                        guard let base = raw.baseAddress,
                              let ctx = CGContext(
                                  data: base,
                                  width: 1,
                                  height: 1,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 4,
                                  space: cs,
                                  bitmapInfo: bitmapInfo
                              ) else {
                            return false
                        }
                        ctx.interpolationQuality = .none
                        ctx.setBlendMode(.copy)
                        ctx.draw(dot, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                        return true
                    }
                    guard ok, px[0] <= 4, px[1] <= 4, px[2] <= 4 else { return false }
                }
            }
            return true
        }

        if activeW < cg.width {
            let rightRect = CGRect(x: activeW, y: 0, width: cg.width - activeW, height: activeH)
            guard stripSamplesAreBlack(rightRect) else { return cg }
        }
        if activeH < cg.height {
            let bottomRect = CGRect(x: 0, y: activeH, width: cg.width, height: cg.height - activeH)
            guard stripSamplesAreBlack(bottomRect) else { return cg }
        }

        guard let cropped = cg.cropping(to: CGRect(x: 0, y: 0, width: activeW, height: activeH)) else {
            return cg
        }
        let dstW = (targetSize.width.isFinite && targetSize.width >= 2) ? Int(targetSize.width.rounded()) : cg.width
        let dstH = (targetSize.height.isFinite && targetSize.height >= 2) ? Int(targetSize.height.rounded()) : cg.height
        return scaleCGImageFast(cropped, toWidth: dstW, height: dstH) ?? cropped
    }

    static func captureDesktop(display:SCDisplay,available:SCShareableContent,excludedWindows:[SCWindow],
                               onlyWindow:SCWindow?=nil,ownApps precomputedOwnApps:[SCRunningApplication]?=nil,
                               size:(width:Int,height:Int),
                               validate:() throws -> Void) async throws -> (CGImage,String,Bool) {
        func configuration()->SCStreamConfiguration {
            let config=SCStreamConfiguration()
            config.width=size.width
            config.height=size.height
            config.pixelFormat=kCVPixelFormatType_32BGRA
            config.capturesAudio=false
            config.showsCursor=false
            config.shouldBeOpaque=true
            config.scalesToFit=true
            config.preservesAspectRatio=false
            config.colorSpaceName=CGColorSpace.sRGB
            return config
        }
        let filter:SCContentFilter
        if let onlyWindow {
            filter=SCContentFilter(display:display,including:[onlyWindow])
        } else {
            let ownApps: [SCRunningApplication]
            if let precomputedOwnApps {
                ownApps = precomputedOwnApps
            } else {
                ownApps = await ownApplications(in: available)
            }
            filter = !ownApps.isEmpty
                ? SCContentFilter(display:display,excludingApplications:ownApps,exceptingWindows:[])
                : SCContentFilter(display:display,excludingWindows:excludedWindows)
        }
        let routePrefix = onlyWindow != nil ? "SC.underlay" : "SC.desktop"
        let displaySize = (display.frame.width > 0 && display.frame.height > 0)
            ? display.frame.size
            : CGSize(width: display.width, height: display.height)
        let targetSize = CGSize(width: size.width, height: size.height)
        do {
            let rawShot=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:configuration())
            let shot=stripBlackLetterboxIfNeeded(rawShot,displaySize:displaySize,targetSize:targetSize)
            if usable(shot) {return (shot,routePrefix,false)}
        } catch {
            guard DesktopCapture.transientCaptureError(error as NSError) != nil else {throw error}
        }
        try validate()
        let image=try await SingleFrameOutput.capture(filter,configuration:configuration())
        return (image,routePrefix+".stream",false)
    }
    /// On-demand 1:1 native Retina ROI capture for visual caret / local edit-state verification.
    /// Mirrors `captureDesktop`: pass `onlyWindow: nil` for normal display capture excluding AirCue's
    /// own apps (preserving same-PID popovers/sheets and respecting occluding windows); reserve
    /// `onlyWindow` ONLY for the `ownMenu` underlay case.
    /// Defaults `ignoreBlankValidation = true` so uniform empty input boxes (white/dark) succeed.
    static func captureNativeROI(
        display: SCDisplay,
        available: SCShareableContent,
        onlyWindow: SCWindow? = nil,
        excludedWindows: [SCWindow],
        ownApps precomputedOwnApps: [SCRunningApplication]? = nil,
        roiInDisplayPoints: CGRect,
        backingScale: CGFloat,
        ignoreBlankValidation: Bool = true,
        validate: () throws -> Void
    ) async throws -> CGImage {
        let displayLocal = CGRect(origin: .zero, size: display.frame.size)
        let clampedROI = roiInDisplayPoints.intersection(displayLocal)
        guard !clampedROI.isNull, !clampedROI.isEmpty,
              clampedROI.width >= 4, clampedROI.height >= 4 else {
            throw DiveError("ROI 区域无效。")
        }
        let scale = max(1.0, backingScale.isFinite ? backingScale : 1.0)
        func configuration() -> SCStreamConfiguration {
            let config = SCStreamConfiguration()
            config.sourceRect = clampedROI
            config.width = max(16, Int((clampedROI.width * scale).rounded()))
            config.height = max(16, Int((clampedROI.height * scale).rounded()))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.capturesAudio = false
            config.showsCursor = false
            config.shouldBeOpaque = true
            config.scalesToFit = true
            config.preservesAspectRatio = false
            config.colorSpaceName = CGColorSpace.sRGB
            return config
        }
        let filter: SCContentFilter
        if let onlyWindow {
            filter = SCContentFilter(display: display, including: [onlyWindow])
        } else {
            let ownApps: [SCRunningApplication]
            if let precomputedOwnApps {
                ownApps = precomputedOwnApps
            } else {
                ownApps = await ownApplications(in: available)
            }
            filter = !ownApps.isEmpty
                ? SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                : SCContentFilter(display: display, excludingWindows: excludedWindows)
        }
        try Task.checkCancellation()
        try validate()
        do {
            let shot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration())
            if shot.width >= 16 && shot.height >= 16 && (ignoreBlankValidation || usable(shot)) {
                return shot
            }
        } catch {
            guard DesktopCapture.transientCaptureError(error as NSError) != nil else { throw error }
        }
        try validate()
        let image = try await SingleFrameOutput.capture(filter, configuration: configuration())
        guard image.width >= 16 && image.height >= 16 && (ignoreBlankValidation || usable(image)) else {
            throw DiveError("ROI 采集尺寸不足。")
        }
        return image
    }
    static func displayCrop(window:CGRect,display:CGRect) -> CGRect? {
        guard display.contains(window),!window.isEmpty else {return nil}
        return window.offsetBy(dx:-display.minX,dy:-display.minY)
    }
    static func capture(window:SCWindow,available:SCShareableContent,size:(width:Int,height:Int),
                        validate:() throws -> Void) async throws -> (CGImage,String,Bool) {
        func configuration()->SCStreamConfiguration {
            let config=SCStreamConfiguration()
            config.width=size.width
            config.height=size.height
            config.capturesAudio=false
            if #available(macOS 14.2,*) {config.includeChildWindows=true}
            config.showsCursor=false
            config.ignoreShadowsSingleWindow=true
            config.shouldBeOpaque=true
            config.scalesToFit=true
            config.preservesAspectRatio=true
            config.colorSpaceName=CGColorSpace.sRGB
            return config
        }
        let filter=SCContentFilter(desktopIndependentWindow:window)
        let original:Int
        do {
            let shot=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:configuration())
            if usable(shot) {return (shot,"SC.window",false)}
            original=0
        } catch {
            guard DesktopCapture.transientCaptureError(error as NSError) != nil else {throw error}
            original=(error as NSError).code
        }
        try validate()
        if TurboPrivacyPolicy.isPrivacyEnforced && DesktopCapture.Window(id:window.windowID,bounds:window.frame).reportedUnshared {
            // Keep only native control geometry in this path. A constant empty
            // local image cannot be used for planning, OCR or uploaded.
            guard let context=CGContext(data:nil,width:2,height:2,bitsPerComponent:8,bytesPerRow:0,
                                        space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0),
                  let empty=context.makeImage() else {throw DiveError("此窗口没有提供可用画面。")}
            return (empty,"AX.only[\(original)]",true)
        }
        // A cropped display is used only with an explicit one-window include
        // list. Never fall through to an unfiltered desktop screenshot.
        if let display=available.displays.first(where:{$0.frame.contains(window.frame)}),
           let crop=displayCrop(window:window.frame,display:display.frame) {
            let isolated=SCContentFilter(display:display,including:[window])
            let config=configuration()
            config.sourceRect=crop
            config.ignoreShadowsDisplay=true
            do {
                let image=try await SCScreenshotManager.captureImage(contentFilter:isolated,configuration:config)
                if usable(image) {return (image,"SC.filtered[\(original)]",false)}
            } catch {
                guard DesktopCapture.transientCaptureError(error as NSError) != nil else {throw error}
            }
        }
        try validate()
        let image=try await SingleFrameOutput.capture(filter,configuration:configuration())
        let peers=available.windows.filter{$0.owningApplication?.processID==window.owningApplication?.processID &&
            $0.frame.intersects(window.frame) && $0.isOnScreen}.count
        return (image,"SC.stream[\(original)] layers=\(peers)",false)
    }
}

/// Task-scoped reusable single-window SCStream slot with latest-frame-wins
/// semantics, post-action freshness enforcement, and graceful fallback.
final class FrameSlot: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    private struct CachedFrame {
        let windowID: CGWindowID
        let width: Int
        let height: Int
        let image: CGImage
        let capturedNs: UInt64
    }
    private struct Waiter {
        let id: UUID
        let windowID: CGWindowID
        let width: Int
        let height: Int
        let thresholdNs: UInt64
        let continuation: CheckedContinuation<CGImage?, Never>
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aircue.mac.window-frame", qos: .userInitiated)
    private var stream: SCStream?
    private var activeWindowID: CGWindowID?
    private var activeWidth = 0
    private var activeHeight = 0
    private var cached: CachedFrame?
    private var minTimestampNs: UInt64 = 0
    private var streamGeneration: UInt64 = 0
    private var failed = false
    private var waiters = [Waiter]()
    private var onFrameCallback: (@Sendable (CGImage) -> Void)?

    func setFrameObserver(_ callback: (@Sendable (CGImage) -> Void)?) {
        lock.withLock { onFrameCallback = callback }
    }

    deinit {
        invalidate()
    }

    private static func hostNowNs() -> UInt64 {
        let scaled = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default)
        return UInt64(max(0, scaled.value))
    }

    func invalidateCachedFrame() {
        markNotBefore(ns: Self.hostNowNs())
    }

    func markNotBefore(ns: UInt64 = hostNowNs()) {
        lock.withLock {
            minTimestampNs = max(minTimestampNs, ns)
            if let c = cached, c.capturedNs < minTimestampNs {
                cached = nil
            }
        }
    }

    func invalidate() {
        let (oldStream, pending) = lock.withLock { () -> (SCStream?, [Waiter]) in
            streamGeneration &+= 1
            let s = stream
            stream = nil
            activeWindowID = nil
            activeWidth = 0
            activeHeight = 0
            cached = nil
            failed = false
            let w = waiters
            waiters.removeAll()
            return (s, w)
        }

        for waiter in pending {
            waiter.continuation.resume(returning: nil)
        }
        if let oldStream {
            try? oldStream.removeStreamOutput(self, type: .screen)
            oldStream.stopCapture(completionHandler: nil)
        }
    }

    private func resolveWaiter(id: UUID, image: CGImage?) {
        lock.lock()
        let index = waiters.firstIndex { $0.id == id }
        let waiter = index.map { waiters.remove(at: $0) }
        lock.unlock()
        waiter?.continuation.resume(returning: image)
    }

    private func failStream(_ target: SCStream) {
        lock.lock()
        guard stream === target else {
            lock.unlock()
            return
        }
        stream = nil
        failed = true
        cached = nil
        let pending = waiters
        waiters.removeAll()
        lock.unlock()

        for waiter in pending {
            waiter.continuation.resume(returning: nil)
        }
        try? target.removeStreamOutput(self, type: .screen)
        target.stopCapture(completionHandler: nil)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failStream(stream)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let pixels = buffer.imageBuffer else { return }
        var cg: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &cg) == noErr, let frame = cg else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let frameNs: UInt64
        if pts.isNumeric {
            let scaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
            frameNs = scaled.value > 0 ? UInt64(scaled.value) : Self.hostNowNs()
        } else {
            frameNs = Self.hostNowNs()
        }

        let (ready, observer) = lock.withLock { () -> ([Waiter], (@Sendable (CGImage) -> Void)?) in
            guard self.stream === stream, let winID = activeWindowID else { return ([], nil) }
            guard frameNs >= minTimestampNs else { return ([], nil) }
            let width = activeWidth
            let height = activeHeight
            cached = CachedFrame(windowID: winID, width: width, height: height, image: frame, capturedNs: frameNs)
            var matched = [Waiter]()
            var remaining = [Waiter]()
            for waiter in waiters {
                if waiter.windowID == winID && waiter.width == width && waiter.height == height && frameNs >= waiter.thresholdNs {
                    matched.append(waiter)
                } else {
                    remaining.append(waiter)
                }
            }
            waiters = remaining
            return (matched, onFrameCallback)
        }

        for waiter in ready {
            waiter.continuation.resume(returning: frame)
        }
        observer?(frame)
    }

    private func ensureStream(for window: SCWindow, size: (width: Int, height: Int)) async throws {
        enum ActionState {
            case reuse
            case create(SCStream?, [Waiter], UInt64)
        }
        let state = lock.withLock { () -> ActionState in
            if stream != nil, !failed, activeWindowID == window.windowID,
               activeWidth == size.width, activeHeight == size.height {
                return .reuse
            }
            streamGeneration &+= 1
            let gen = streamGeneration
            let oldStream = stream
            let oldWaiters = waiters
            stream = nil
            waiters.removeAll()
            cached = nil
            failed = false
            activeWindowID = window.windowID
            activeWidth = size.width
            activeHeight = size.height
            return .create(oldStream, oldWaiters, gen)
        }
        guard case .create(let oldStream, let oldWaiters, let gen) = state else { return }

        for waiter in oldWaiters {
            waiter.continuation.resume(returning: nil)
        }
        if let oldStream {
            try? oldStream.removeStreamOutput(self, type: .screen)
            try? await oldStream.stopCapture()
        }

        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 10)
        config.capturesAudio = false
        if #available(macOS 14.2, *) { config.includeChildWindows = true }
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.colorSpaceName = CGColorSpace.sRGB

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)

        let installed = lock.withLock { () -> Bool in
            guard streamGeneration == gen, activeWindowID == window.windowID,
                  activeWidth == size.width, activeHeight == size.height else {
                return false
            }
            stream = newStream
            return true
        }
        guard installed else {
            try? newStream.removeStreamOutput(self, type: .screen)
            return
        }

        do {
            try await newStream.startCapture()
        } catch {
            failStream(newStream)
            throw error
        }

        let stillValid = lock.withLock {
            self.stream === newStream && self.streamGeneration == gen
        }
        if !stillValid {
            try? newStream.removeStreamOutput(self, type: .screen)
            try? await newStream.stopCapture()
        }
    }

    func latestFrame(for window: SCWindow, available: SCShareableContent, size: (width: Int, height: Int),
                     maxAgeMs: Int = 260, notBeforeNs: UInt64 = 0,
                     validate: () throws -> Void) async throws -> (CGImage, String, Bool) {
        try Task.checkCancellation()
        try validate()

        let nowNs = Self.hostNowNs()
        let hit = lock.withLock { () -> CGImage? in
            let thresholdNs = max(minTimestampNs, notBeforeNs)
            return cached.flatMap { c -> CGImage? in
                guard c.windowID == window.windowID, c.width == size.width, c.height == size.height,
                      c.capturedNs >= thresholdNs else { return nil }
                let ageNs = nowNs >= c.capturedNs ? (nowNs - c.capturedNs) : 0
                guard ageNs < UInt64(maxAgeMs) * 1_000_000 else { return nil }
                return c.image
            }
        }

        if let hit, WindowFrames.usable(hit) {
            return (hit, "SC.slot", false)
        }

        if TurboPrivacyPolicy.isPrivacyEnforced && DesktopCapture.Window(id: window.windowID, bounds: window.frame).reportedUnshared {
            invalidate()
            return try await WindowFrames.capture(window: window, available: available, size: size, validate: validate)
        }

        do {
            try await ensureStream(for: window, size: size)
        } catch {
            invalidate()
            return try await WindowFrames.capture(window: window, available: available, size: size, validate: validate)
        }

        let waiterID = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            self?.resolveWaiter(id: waiterID, image: nil)
        }
        let received: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                enum WaitState {
                    case immediate(CGImage?)
                    case waiting
                }
                let state = lock.withLock { () -> WaitState in
                    if failed || stream == nil || activeWindowID != window.windowID ||
                        activeWidth != size.width || activeHeight != size.height {
                        return .immediate(nil)
                    }
                    let thresholdNs = max(minTimestampNs, notBeforeNs)
                    if let c = cached, c.windowID == window.windowID, c.width == size.width, c.height == size.height,
                       c.capturedNs >= thresholdNs {
                        return .immediate(c.image)
                    }
                    waiters.append(Waiter(id: waiterID, windowID: window.windowID, width: size.width,
                                          height: size.height, thresholdNs: thresholdNs, continuation: cont))
                    return .waiting
                }
                if case .immediate(let img) = state {
                    cont.resume(returning: img)
                }
            }
        } onCancel: { [weak self] in
            self?.resolveWaiter(id: waiterID, image: nil)
        }
        timeoutTask.cancel()

        try Task.checkCancellation()
        try validate()
        if let received, WindowFrames.usable(received) {
            return (received, "SC.slot", false)
        }
        invalidate()
        return try await WindowFrames.capture(window: window, available: available, size: size, validate: validate)
    }
}

/// Persistent zero-copy display `SCStream` (`420f`) 4-slot ring buffer with adaptive rate control
/// (`0 Hz` stopped/idle, `3 Hz` listening, `30 Hz` active task), lazy `VTCreateCGImageFromCVPixelBuffer`
/// materialization, `Accelerate` `vImageScale_Planar8` Plane-0 `320×200` luma extraction, and
/// synchronous privacy purge on lock, secure input, vault/blocked app switch, and display/space change.
final class DisplayFrameRing: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    static let stoppedRateHz: Double = 0
    static let listeningRateHz: Double = 3
    static let activeTaskRateHz: Double = 30
    static let slotCount = 4

    private struct RingSlot {
        let pixelBuffer: CVPixelBuffer
        let capturedNs: UInt64
        let displayID: CGDirectDisplayID
        let bounds: CGRect
        let filterGen: UInt64
    }

    private struct StreamTarget {
        let display: SCDisplay
        let displayID: CGDirectDisplayID
        let bounds: CGRect
        let ownApps: [SCRunningApplication]
        let ownPIDs: Set<pid_t>
        let size: (width: Int, height: Int)
    }

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "com.aircue.mac.display-ring", qos: .userInitiated)
    private let privacyFloorProvider: @Sendable () -> Bool
    private let usesCustomPrivacyFloor: Bool
    private let nowNsProvider: @Sendable () -> UInt64

    private var slots = [RingSlot?](repeating: nil, count: DisplayFrameRing.slotCount)
    private var writeIndex = 0
    private var stream: SCStream?
    private var activeTarget: StreamTarget?
    private var configuredTarget: StreamTarget?
    private var desiredRateHz: Double = 0
    private var activeRateHz: Double = 0
    private var isScreensaverActive = false
    private var filterGeneration: UInt64 = 1
    private var streamEpoch: UInt64 = 0
    private var minTimestampNs: UInt64 = 0
    private var transitionChain: Task<Void, Never>?
    private var observerTokens = [(NotificationCenter, NSObjectProtocol)]()

    var currentRateHz: Double {
        lock.withLock { activeRateHz }
    }

    var isRunning: Bool {
        lock.withLock { stream != nil && activeRateHz > 0 }
    }

    var bufferedSlotCount: Int {
        lock.withLock { slots.reduce(0) { $0 + ($1 != nil ? 1 : 0) } }
    }

    init(
        privacyFloor: (@Sendable () -> Bool)? = nil,
        nowNsProvider: (@Sendable () -> UInt64)? = nil
    ) {
        self.usesCustomPrivacyFloor = privacyFloor != nil
        self.privacyFloorProvider = privacyFloor ?? { Self.defaultPrivacyFloorPasses() }
        self.nowNsProvider = nowNsProvider ?? { Self.hostNowNs() }
        super.init()
        registerPrivacyObservers()
    }

    deinit {
        let tokens = lock.withLock { () -> [(NotificationCenter, NSObjectProtocol)] in
            let current = observerTokens
            observerTokens.removeAll()
            return current
        }
        for (center, token) in tokens {
            center.removeObserver(token)
        }
        stop()
    }

    private static func hostNowNs() -> UInt64 {
        let scaled = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default)
        return UInt64(max(0, scaled.value))
    }

    private static func defaultPrivacyFloorPasses() -> Bool {
        guard CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return false
        }
        if let front = NSWorkspace.shared.frontmostApplication {
            let pid = front.processIdentifier
            let bundle = front.bundleIdentifier ?? ""
            if pid != getpid(),
               (AppTarget.blocked(bundle)
                || (TurboPrivacyPolicy.isPrivacyEnforced
                    && (EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                        || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle)))) {
                return false
            }
        }
        return true
    }

    private func checkPrivacyFloor(displayBounds: CGRect?) -> Bool {
        guard !lock.withLock({ isScreensaverActive }) else { return false }
        guard privacyFloorProvider() else { return false }
        if TurboPrivacyPolicy.isPrivacyEnforced,
           !usesCustomPrivacyFloor,
           let bounds = displayBounds, !bounds.isNull, !bounds.isEmpty {
            guard VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                ownPID: getpid(),
                displayBounds: bounds,
                excludingNotificationBundles: false
            ) else {
                return false
            }
        }
        return true
    }

    private func registerPrivacyObservers() {
        let distCenter = DistributedNotificationCenter.default()
        let wsCenter = NSWorkspace.shared.notificationCenter
        let appCenter = NotificationCenter.default

        let lockToken = distCenter.addObserver(
            forName: AudioInputGuard.screenLockedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stop()
        }
        let unlockToken = distCenter.addObserver(
            forName: AudioInputGuard.screenUnlockedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.lock.withLock { self?.isScreensaverActive = false }
        }
        let saverStartToken = distCenter.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstart"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.isScreensaverActive = true }
            self.stop()
        }
        let saverStopToken = distCenter.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstop"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.lock.withLock { self?.isScreensaverActive = false }
        }
        let spaceToken = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stop()
        }
        let appToken = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            if TurboPrivacyPolicy.isLiveSecureInputBlocked() || AudioInputGuard.shared.isScreenLocked {
                self.stop()
                return
            }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != getpid() {
                let bundle = app.bundleIdentifier ?? ""
                if AppTarget.blocked(bundle)
                    || (TurboPrivacyPolicy.isPrivacyEnforced
                        && (EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                            || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle))) {
                    self.stop()
                }
            }
        }
        let screenToken = appCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.stop()
        }

        lock.withLock {
            observerTokens = [
                (distCenter, lockToken),
                (distCenter, unlockToken),
                (distCenter, saverStartToken),
                (distCenter, saverStopToken),
                (wsCenter, spaceToken),
                (wsCenter, appToken),
                (appCenter, screenToken)
            ]
        }
    }

    private static func makeConfiguration(size: (width: Int, height: Int), hz: Double) -> SCStreamConfiguration {
        let evenW = max(2, (size.width / 2) * 2)
        let evenH = max(2, (size.height / 2) * 2)
        let config = SCStreamConfiguration()
        config.width = evenW
        config.height = evenH
        config.capturesAudio = false
        config.showsCursor = false
        config.shouldBeOpaque = true
        config.scalesToFit = true
        config.preservesAspectRatio = false
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.queueDepth = 8
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let clampedHz = max(0.1, min(60.0, hz))
        let intervalMs = max(16, Int32((1000.0 / clampedHz).rounded()))
        config.minimumFrameInterval = CMTime(value: CMTimeValue(intervalMs), timescale: 1000)
        return config
    }

    private static func resolveOwnApps(_ ownApps: [SCRunningApplication]) async -> [SCRunningApplication] {
        if !ownApps.isEmpty { return ownApps }
        if #available(macOS 14.4, *), let own = try? await SCShareableContent.currentProcess {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let matched = (own.applications + own.windows.compactMap(\.owningApplication)).filter { $0.processID == ownPID }
            if !matched.isEmpty { return matched }
        }
        return []
    }

    private func enqueueTransition(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let prev = lock.withLock { transitionChain }
        let task = Task {
            _ = await prev?.value
            try await work()
        }
        let anchor = Task<Void, Never> {
            _ = try? await task.value
        }
        lock.withLock {
            transitionChain = anchor
        }
        try await task.value
    }

    /// Ensures the persistent `onlyWindow: nil` display stream is running for `display` at `hz`.
    func ensureActive(
        display: SCDisplay,
        ownApps: [SCRunningApplication],
        size: (width: Int, height: Int),
        hz: Double
    ) async throws {
        try Task.checkCancellation()
        let resolvedOwnApps = await Self.resolveOwnApps(ownApps)
        guard !resolvedOwnApps.isEmpty else {
            throw DiveError("无法排除自身应用窗口，已拒绝启动显示采集环。")
        }
        let target = StreamTarget(
            display: display,
            displayID: display.displayID,
            bounds: display.frame,
            ownApps: resolvedOwnApps,
            ownPIDs: Set(resolvedOwnApps.map(\.processID)),
            size: (width: max(2, (size.width / 2) * 2), height: max(2, (size.height / 2) * 2))
        )
        lock.withLock {
            configuredTarget = target
            desiredRateHz = hz > 0 ? hz : 0
        }
        try await enqueueTransition { [weak self] in
            guard let self else { return }
            try await self.applyTransition(target: target, hz: hz)
        }
    }

    /// Adaptive frame rate control (`0 Hz` stops stream cleanly; `3 Hz` listening; `30 Hz` active task).
    func setRate(hz: Double) async {
        let normalized = (hz.isFinite && hz > 0) ? hz : 0
        let target = lock.withLock { () -> StreamTarget? in
            desiredRateHz = normalized
            return configuredTarget ?? activeTarget
        }
        if normalized <= 0 {
            // Immediately drop buffered frames and stop active capture synchronously so zero
            // idle menu-bar sharing pills remain even while awaiting transition completion.
            stop()
            try? await enqueueTransition { [weak self] in
                guard let self else { return }
                try await self.applyTransition(target: target, hz: 0)
            }
            return
        }
        guard let target else { return }
        try? await enqueueTransition { [weak self] in
            guard let self else { return }
            try await self.applyTransition(target: target, hz: normalized)
        }
    }

    private func applyTransition(target: StreamTarget?, hz: Double) async throws {
        try Task.checkCancellation()
        let normalized = (hz.isFinite && hz > 0) ? hz : 0
        guard normalized > 0, let target, checkPrivacyFloor(displayBounds: target.bounds) else {
            let old = lock.withLock { () -> SCStream? in
                streamEpoch &+= 1
                let s = stream
                stream = nil
                activeTarget = nil
                activeRateHz = 0
                filterGeneration &+= 1
                minTimestampNs = max(minTimestampNs, nowNsProvider())
                for i in slots.indices { slots[i] = nil }
                return s
            }
            if let old {
                try? old.removeStreamOutput(self, type: .screen)
                try? await old.stopCapture()
            }
            return
        }

        enum Step {
            case updateConfig(SCStream, sizeChanged: Bool)
            case updateFilterAndConfig(SCStream)
            case recreate(SCStream?, UInt64)
        }

        let step = lock.withLock { () -> Step in
            if let existing = stream, let cur = activeTarget, cur.displayID == target.displayID {
                let sameFilter = cur.ownPIDs == target.ownPIDs && cur.bounds.equalTo(target.bounds)
                let sizeChanged = cur.size.width != target.size.width || cur.size.height != target.size.height
                if sameFilter {
                    return .updateConfig(existing, sizeChanged: sizeChanged)
                }
                return .updateFilterAndConfig(existing)
            }
            streamEpoch &+= 1
            let epoch = streamEpoch
            let old = stream
            stream = nil
            activeTarget = nil
            activeRateHz = 0
            filterGeneration &+= 1
            minTimestampNs = max(minTimestampNs, nowNsProvider())
            for i in slots.indices { slots[i] = nil }
            return .recreate(old, epoch)
        }

        let config = Self.makeConfiguration(size: target.size, hz: normalized)
        // Proven `onlyWindow: nil` display filter excluding AirCue's own processes.
        let filter = SCContentFilter(display: target.display, excludingApplications: target.ownApps, exceptingWindows: [])

        switch step {
        case .updateConfig(let existing, let sizeChanged):
            if sizeChanged {
                let now = nowNsProvider()
                lock.withLock {
                    self.filterGeneration &+= 1
                    self.minTimestampNs = max(self.minTimestampNs, now)
                    for i in self.slots.indices { self.slots[i] = nil }
                }
            }
            do {
                try await existing.updateConfiguration(config)
                guard checkPrivacyFloor(displayBounds: target.bounds) else {
                    stop()
                    return
                }
                let now = nowNsProvider()
                lock.withLock {
                    if self.stream === existing {
                        self.activeTarget = target
                        self.activeRateHz = normalized
                        if sizeChanged {
                            self.filterGeneration &+= 1
                            self.minTimestampNs = max(self.minTimestampNs, now)
                            for i in self.slots.indices { self.slots[i] = nil }
                        }
                    }
                }
                return
            } catch {
                lock.withLock {
                    if self.stream === existing {
                        self.stream = nil
                        self.activeTarget = nil
                        self.activeRateHz = 0
                    }
                }
                try? existing.removeStreamOutput(self, type: .screen)
                try? await existing.stopCapture()
            }

        case .updateFilterAndConfig(let existing):
            let preNow = nowNsProvider()
            lock.withLock {
                self.filterGeneration &+= 1
                self.minTimestampNs = max(self.minTimestampNs, preNow)
                for i in self.slots.indices { self.slots[i] = nil }
            }
            do {
                try await existing.updateContentFilter(filter)
                try await existing.updateConfiguration(config)
                guard checkPrivacyFloor(displayBounds: target.bounds) else {
                    stop()
                    return
                }
                let postNow = nowNsProvider()
                lock.withLock {
                    if self.stream === existing {
                        self.activeTarget = target
                        self.activeRateHz = normalized
                        self.filterGeneration &+= 1
                        self.minTimestampNs = max(self.minTimestampNs, postNow)
                        for i in self.slots.indices { self.slots[i] = nil }
                    }
                }
                return
            } catch {
                lock.withLock {
                    if self.stream === existing {
                        self.stream = nil
                        self.activeTarget = nil
                        self.activeRateHz = 0
                    }
                }
                try? existing.removeStreamOutput(self, type: .screen)
                try? await existing.stopCapture()
            }

        case .recreate(let old, _):
            if let old {
                try? old.removeStreamOutput(self, type: .screen)
                try? await old.stopCapture()
            }
        }

        // Start a fresh SCStream.
        guard checkPrivacyFloor(displayBounds: target.bounds) else { return }
        let startEpoch = lock.withLock { () -> UInt64 in
            streamEpoch &+= 1
            return streamEpoch
        }
        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        let installed = lock.withLock { () -> Bool in
            guard streamEpoch == startEpoch, desiredRateHz > 0 else { return false }
            stream = newStream
            activeTarget = target
            activeRateHz = normalized
            filterGeneration &+= 1
            return true
        }
        guard installed else {
            try? newStream.removeStreamOutput(self, type: .screen)
            return
        }

        do {
            try await newStream.startCapture()
        } catch {
            lock.withLock {
                if self.stream === newStream {
                    self.stream = nil
                    self.activeTarget = nil
                    self.activeRateHz = 0
                }
            }
            try? newStream.removeStreamOutput(self, type: .screen)
            throw error
        }

        let stillValid = lock.withLock {
            self.stream === newStream && self.streamEpoch == startEpoch && self.desiredRateHz > 0
        } && checkPrivacyFloor(displayBounds: target.bounds)
        if !stillValid {
            lock.withLock {
                if self.stream === newStream {
                    self.stream = nil
                    self.activeTarget = nil
                    self.activeRateHz = 0
                    self.filterGeneration &+= 1
                    for i in self.slots.indices { self.slots[i] = nil }
                }
            }
            try? newStream.removeStreamOutput(self, type: .screen)
            try? await newStream.stopCapture()
        }
    }

    nonisolated func canServe(displayID: CGDirectDisplayID, bounds: CGRect, minWidth: Int, minHeight: Int) -> Bool {
        lock.withLock {
            guard stream != nil, activeRateHz > 0, let target = activeTarget else { return false }
            return target.displayID == displayID
                && target.bounds.close(to: bounds, tolerance: 1.0)
                && target.size.width >= minWidth
                && target.size.height >= minHeight
        }
    }

    /// Advances `minTimestampNs` monotonically to `ticks` without wiping slots captured at or after `ticks`.
    nonisolated func advanceMinTimestamp(to ticks: UInt64) {
        lock.withLock {
            if ticks > minTimestampNs {
                minTimestampNs = ticks
            }
            for i in slots.indices {
                if let slot = slots[i], slot.capturedNs < minTimestampNs {
                    slots[i] = nil
                }
            }
        }
    }

    /// Synchronously drops all retained `CVPixelBuffer` references and invalidates prior timestamps/generations.
    func purge() {
        let now = nowNsProvider()
        lock.withLock {
            filterGeneration &+= 1
            minTimestampNs = max(minTimestampNs, now)
            for i in slots.indices {
                slots[i] = nil
            }
        }
    }

    /// Synchronously stops any active display stream and purges all ring slots (zero idle sharing pill).
    func stop() {
        let now = nowNsProvider()
        let activeStream = lock.withLock { () -> SCStream? in
            streamEpoch &+= 1
            desiredRateHz = 0
            activeRateHz = 0
            filterGeneration &+= 1
            minTimestampNs = max(minTimestampNs, now)
            for i in slots.indices {
                slots[i] = nil
            }
            let s = stream
            stream = nil
            activeTarget = nil
            return s
        }
        if let activeStream {
            try? activeStream.removeStreamOutput(self, type: .screen)
            activeStream.stopCapture(completionHandler: nil)
        }
    }

    /// Lazy consumer pull: enforces privacy floor + WindowServer display sweep, extracts
    /// `320×200` luma from `420f` Plane 0 via `Accelerate` `vImageScale_Planar8` (`<0.3ms`),
    /// and materializes `CGImage` lazily via `VTCreateCGImageFromCVPixelBuffer` only when pulled.
    func pullLatest(
        displayID: CGDirectDisplayID,
        notBeforeNs: UInt64 = 0,
        maxAgeNs: UInt64
    ) -> (image: CGImage, luma320x200: [UInt8], capturedNs: UInt64)? {
        guard let result = pullLatestWithBounds(
            displayID: displayID,
            notBeforeNs: notBeforeNs,
            maxAgeNs: maxAgeNs
        ) else {
            return nil
        }
        return (image: result.image, luma320x200: result.luma320x200, capturedNs: result.capturedNs)
    }

    private func pickHotSlot(
        displayID: CGDirectDisplayID,
        notBeforeNs: UInt64,
        maxAgeNs: UInt64
    ) -> (slot: RingSlot, gen: UInt64)? {
        let liveBounds = CGDisplayBounds(displayID)
        let preBounds = lock.withLock { activeTarget?.bounds } ?? (liveBounds.isEmpty ? nil : liveBounds)
        guard checkPrivacyFloor(displayBounds: preBounds) else {
            stop()
            return nil
        }

        let nowNs = nowNsProvider()
        let picked: (slot: RingSlot, gen: UInt64, expectedSize: (width: Int, height: Int)?)? = lock.withLock {
            let thresholdNs = max(notBeforeNs, minTimestampNs)
            var newest: RingSlot?
            for candidate in slots {
                guard let slot = candidate,
                      slot.displayID == displayID,
                      slot.filterGen == filterGeneration,
                      slot.capturedNs >= thresholdNs else { continue }
                let ageNs = nowNs >= slot.capturedNs ? (nowNs - slot.capturedNs) : 0
                guard ageNs <= maxAgeNs else { continue }
                if let existing = newest {
                    if slot.capturedNs > existing.capturedNs {
                        newest = slot
                    }
                } else {
                    newest = slot
                }
            }
            let expected = activeTarget.flatMap { $0.displayID == displayID ? $0.size : nil }
            return newest.map { ($0, filterGeneration, expected) }
        }
        guard let (slot, pulledGen, expectedSize) = picked else { return nil }

        if let expectedSize {
            let pbWidth = CVPixelBufferGetWidth(slot.pixelBuffer)
            let pbHeight = CVPixelBufferGetHeight(slot.pixelBuffer)
            guard pbWidth == expectedSize.width && pbHeight == expectedSize.height else {
                purge()
                return nil
            }
        }

        let liveDisplayBounds = CGDisplayBounds(displayID)
        if !liveDisplayBounds.isEmpty && !liveDisplayBounds.equalTo(slot.bounds) {
            stop()
            return nil
        }

        return (slot, pulledGen)
    }

    private func finalizeHotSlot(_ slot: RingSlot, pulledGen: UInt64) -> Bool {
        guard checkPrivacyFloor(displayBounds: slot.bounds) else {
            stop()
            return false
        }
        return lock.withLock {
            slot.filterGen == filterGeneration && slot.capturedNs >= minTimestampNs && pulledGen == filterGeneration
        }
    }

    /// Extended lazy consumer pull returning the slot's locked `bounds` alongside `image`,
    /// `luma320x200`, and `capturedNs` for caller-side display-coordinate consistency checks.
    func pullLatestWithBounds(
        displayID: CGDirectDisplayID,
        notBeforeNs: UInt64 = 0,
        maxAgeNs: UInt64
    ) -> (image: CGImage, luma320x200: [UInt8], capturedNs: UInt64, bounds: CGRect)? {
        guard let (slot, pulledGen) = pickHotSlot(
            displayID: displayID,
            notBeforeNs: notBeforeNs,
            maxAgeNs: maxAgeNs
        ) else {
            return nil
        }

        var materialized: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(slot.pixelBuffer, options: nil, imageOut: &materialized) == noErr,
              let image = materialized else {
            return nil
        }
        guard let luma = Self.extractLuma320x200(from: slot.pixelBuffer)
                ?? (try? Picture.luma(image, width: Picture.sampleWidth, height: Picture.sampleHeight)) else {
            return nil
        }

        guard finalizeHotSlot(slot, pulledGen: pulledGen) else { return nil }
        return (image: image, luma320x200: luma, capturedNs: slot.capturedNs, bounds: slot.bounds)
    }

    /// Lightweight luma-only consumer pull returning `luma320x200`, `bounds`, and `capturedNs`
    /// from the matching hot ring slot without materializing a `CGImage`.
    func pullLatestLumaWithBounds(
        displayID: CGDirectDisplayID,
        maxAgeNs: UInt64,
        notBeforeNs: UInt64 = 0
    ) -> (luma320x200: [UInt8], bounds: CGRect, capturedNs: UInt64)? {
        guard let (slot, pulledGen) = pickHotSlot(
            displayID: displayID,
            notBeforeNs: notBeforeNs,
            maxAgeNs: maxAgeNs
        ) else {
            return nil
        }
        guard let luma = Self.extractLuma320x200(from: slot.pixelBuffer) else {
            return nil
        }
        guard finalizeHotSlot(slot, pulledGen: pulledGen) else { return nil }
        return (luma320x200: luma, bounds: slot.bounds, capturedNs: slot.capturedNs)
    }

    static func extractLuma320x200(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
           || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferIsPlanar(pixelBuffer),
              CVPixelBufferGetPlaneCount(pixelBuffer) >= 1,
              let srcBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
            return nil
        }
        let srcWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let srcHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let srcBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard srcWidth > 0, srcHeight > 0, srcBytesPerRow >= srcWidth else { return nil }

        let dstWidth = Picture.sampleWidth
        let dstHeight = Picture.sampleHeight
        var out = [UInt8](repeating: 0, count: dstWidth * dstHeight)
        let err: vImage_Error = out.withUnsafeMutableBytes { dstRaw in
            var src = vImage_Buffer(
                data: srcBase,
                height: vImagePixelCount(srcHeight),
                width: vImagePixelCount(srcWidth),
                rowBytes: srcBytesPerRow
            )
            var dst = vImage_Buffer(
                data: dstRaw.baseAddress,
                height: vImagePixelCount(dstHeight),
                width: vImagePixelCount(dstWidth),
                rowBytes: dstWidth
            )
            return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
        }
        guard err == kvImageNoError else { return nil }
        return out
    }

    /// Deterministic headless test hook for inserting a `420f` `CVPixelBuffer` directly into the ring.
    func enqueuePixelBufferForTesting(
        _ pixelBuffer: CVPixelBuffer,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        capturedNs: UInt64
    ) {
        guard checkPrivacyFloor(displayBounds: bounds) else {
            stop()
            return
        }
        lock.withLock {
            guard capturedNs >= minTimestampNs else { return }
            slots[writeIndex] = RingSlot(
                pixelBuffer: pixelBuffer,
                capturedNs: capturedNs,
                displayID: displayID,
                bounds: bounds,
                filterGen: filterGeneration
            )
            writeIndex = (writeIndex + 1) % slots.count
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = error
        let stoppedActive = lock.withLock { () -> Bool in
            guard self.stream === stream else { return false }
            self.stream = nil
            self.activeTarget = nil
            self.activeRateHz = 0
            self.filterGeneration &+= 1
            for i in self.slots.indices { self.slots[i] = nil }
            return true
        }
        if stoppedActive {
            try? stream.removeStreamOutput(self, type: .screen)
        }
    }

    // Zero-copy producer: NEVER call `VTCreateCGImageFromCVPixelBuffer` here.
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let pixelBuffer = buffer.imageBuffer else { return }

        let targetBounds = lock.withLock { () -> CGRect? in
            guard self.stream === stream, self.activeRateHz > 0, let target = self.activeTarget else { return nil }
            return target.bounds
        }
        guard let targetBounds else { return }
        guard checkPrivacyFloor(displayBounds: targetBounds) else {
            stop()
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let capturedNs: UInt64
        if pts.isNumeric {
            let scaled = CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default)
            capturedNs = scaled.value > 0 ? UInt64(scaled.value) : nowNsProvider()
        } else {
            capturedNs = nowNsProvider()
        }

        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pbHeight = CVPixelBufferGetHeight(pixelBuffer)

        lock.withLock {
            guard self.stream === stream, self.activeRateHz > 0, let target = self.activeTarget else { return }
            guard pbWidth == target.size.width && pbHeight == target.size.height else { return }
            guard capturedNs >= self.minTimestampNs else { return }
            self.slots[self.writeIndex] = RingSlot(
                pixelBuffer: pixelBuffer,
                capturedNs: capturedNs,
                displayID: target.displayID,
                bounds: target.bounds,
                filterGen: self.filterGeneration
            )
            self.writeIndex = (self.writeIndex + 1) % self.slots.count
        }
    }
}
