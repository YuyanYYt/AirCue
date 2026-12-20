import CoreGraphics
import Foundation
import Vision

/// Local fallback for an editor without an AX value. Recognition never leaves
/// this process. Return only geometry or the comparison result, not UI text.
enum VisualSearch {
    struct Line {
        let value:String
        let rect:CGRect
        let confidence:Float
    }
    static func region(around point:CGPoint,in bounds:CGRect)->CGRect {
        CGRect(x:point.x-315,y:point.y-26,width:630,height:52).intersection(bounds)
    }
    static func matches(_ value:String,query:String) -> Bool {
        let cleanup=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"│｜|▏"))
        func collapseHanSpaces(_ text:String)->String {
            var out=""
            out.reserveCapacity(text.count)
            var pendingSpace=""
            var lastNonSpace:UnicodeScalar?
            for scalar in text.unicodeScalars {
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    pendingSpace.unicodeScalars.append(scalar)
                } else {
                    if !pendingSpace.isEmpty {
                        let bothHan = (lastNonSpace?.properties.isIdeographic == true) && scalar.properties.isIdeographic
                        if !bothHan { out.append(pendingSpace) }
                        pendingSpace.removeAll(keepingCapacity:true)
                    }
                    out.unicodeScalars.append(scalar)
                    lastNonSpace=scalar
                }
            }
            if !pendingSpace.isEmpty { out.append(pendingSpace) }
            return out
        }
        func normalize(_ text:String)->String {
            collapseHanSpaces(text.trimmingCharacters(in:cleanup).precomposedStringWithCanonicalMapping)
        }
        let expected=normalize(query)
        return !expected.isEmpty && expected==normalize(value)
    }
    private static let recognition=DispatchQueue(label:"com.aircue.mac.local.ocr",qos:.userInitiated)
    // Vision can spend seconds loading the language model on first use. Get
    // this out of the input path. A blank buffer needs no screen permission.
    private static let preheat:Void = {
        recognition.async {
            guard let ctx=CGContext(data:nil,width:384,height:96,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),
                let image=ctx.makeImage() else {return}
            try? VNImageRequestHandler(cgImage:image,options:[:]).perform([request(height:48)])
        }
    }()
    static func prepare() {_=preheat}
    private static func request(height:CGFloat)->VNRecognizeTextRequest {
        let req=VNRecognizeTextRequest()
        req.recognitionLanguages=["zh-Hans","en-US"]
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection=false
        req.minimumTextHeight=Float(min(0.2,7/height))
        return req
    }
    private final class Attempt:@unchecked Sendable {
        private let lock=NSLock()
        private var completion:CheckedContinuation<[Line],Never>?
        init(_ continuation:CheckedContinuation<[Line],Never>) {completion=continuation}
        var pending:Bool {lock.withLock{completion != nil}}
        func finish(_ result:[Line]) {
            let callback=lock.withLock {let value=completion;completion=nil;return value}
            callback?.resume(returning:result)
        }
    }
    // A cold Vision request may keep running after the caller no longer
    // needs it. Never block the speech queue or start stale queued requests.
    static func lineCount(in frame:Observation) async -> Int {
        // Diagnostic only. Do not return or persist any recognized strings.
        await lines(in:frame,region:frame.bounds,timeout:2200).count
    }
    static func lines(in frame:Observation,region:CGRect,timeout:Int=650) async -> [Line] {
        guard !Task.isCancelled,!frame.ax.secure else {return []}
        return await withCheckedContinuation { continuation in
            let job=Attempt(continuation)
            DispatchQueue.global(qos:.userInitiated).asyncAfter(deadline:.now() + .milliseconds(timeout)) {job.finish([])}
            recognition.async {
                guard job.pending else {return}
                job.finish(recognize(in:frame,region:region))
            }
        }
    }
    private static func recognize(in frame:Observation,region:CGRect) -> [Line] {
        guard !Task.isCancelled,!frame.ax.secure,!region.isEmpty,!region.isNull else {return []}
        let image=frame.picture.image
        let sx=CGFloat(image.width)/frame.bounds.width,sy=CGFloat(image.height)/frame.bounds.height
        let box=CGRect(x:(region.minX-frame.bounds.minX)*sx,y:(region.minY-frame.bounds.minY)*sy,
                       width:region.width*sx,height:region.height*sy).integral
        guard let crop=image.cropping(to:box),crop.width>10,crop.height>8 else {return []}
        let req=request(height:region.height)
        let handler=VNImageRequestHandler(cgImage:crop,options:[:])
        do {try handler.perform([req])} catch {return []}
        guard !Task.isCancelled else {return []}
        return (req.results ?? []).compactMap { item in
            guard let t=item.topCandidates(1).first,t.confidence>=0.3 else {return nil}
            let r=item.boundingBox
            return Line(value:t.string,rect:CGRect(x:region.minX+region.width*r.minX,
                        y:region.minY+region.height*(1-r.maxY),
                        width:region.width*r.width,height:region.height*r.height),confidence:t.confidence)
        }
    }
    static func prompt(near point:CGPoint,in frame:Observation) async -> CGRect? {
        let matches=await lines(in:frame,region:region(around:point,in:frame.bounds)).filter {
            abs($0.rect.midY-point.y)<18 && $0.rect.minX<point.x+24 &&
                SearchEvidence.matchesPrompt($0.value)
        }
        return matches.count==1 ? matches[0].rect:nil
    }
    static func activatedPrompt(before:Observation,after:Observation,at point:CGPoint?=nil) async -> CGPoint? {
        let largeTextArea = after.ax.focusedRole == "AXTextArea" && (after.ax.focusedFrame?.height ?? 999) > 120
        guard before.pid==after.pid,before.windowID==after.windowID,
              before.bounds.close(to:after.bounds,tolerance:1),
              !largeTextArea,after.ax.focusedRole != "AXSecureTextField" else {return nil}
        let prior:CGRect?
        if let point {
            prior=await prompt(near:point,in:before)
        } else {
            let band=CGRect(x:before.bounds.minX,y:before.bounds.minY,width:before.bounds.width,
                            height:min(before.bounds.height,200))
            let prompts=await lines(in:before,region:band).filter{SearchEvidence.matchesPrompt($0.value)}
            prior=prompts.count==1 ? prompts.first?.rect:nil
        }
        guard let rect=prior else {return nil}
        let focus=rect.center
        let lhs=before.picture.patch(focus,in:before.bounds)
        let rhs=after.picture.patch(focus,in:after.bounds)
        guard !lhs.isEmpty,lhs.count==rhs.count,Core.change(lhs,rhs)>0.012 else {return nil}
        let vicinity=await lines(in:after,region:region(around:focus,in:after.bounds))
        guard !vicinity.contains(where:{$0.rect.intersects(rect.insetBy(dx:-3,dy:0)) && $0.value.count>1}) else {return nil}
        if let input=after.ax.focusedFrame,["AXTextField","AXSearchField","AXComboBox","AXTextArea"].contains(after.ax.focusedRole),
           !input.insetBy(dx:-3,dy:-3).contains(focus) {return nil}
        return focus
    }

    /// Locate a uniquely named visible UI label inside the requested spatial region
    /// when custom web/canvas frameworks (e.g. Tauri, Flutter, Electron) omit AXButton labels.
    static func locateTarget(name: String, region: ClickRequest.SpatialRegion, in frame: Observation) async -> CGPoint? {
        let target = name.trimmed
        guard !target.isEmpty, !frame.limitedSharing, !frame.ax.secure else { return nil }
        let activeArea = frame.effectiveWindowBounds
        let searchArea = region.subrect(of: activeArea).intersection(frame.bounds)
        guard !searchArea.isEmpty else { return nil }
        let detected = await lines(in: frame, region: searchArea, timeout: 650)
        guard !detected.isEmpty else { return nil }

        func isTrafficLightCorner(_ p: CGPoint) -> Bool {
            (p.x - activeArea.minX) < 92 && (p.y - activeArea.minY) < 30
        }

        func iconStrippedMatch(_ raw: String) -> Bool {
            let trimmed = raw.trimmed
            guard target.count >= 2 else { return false }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if parts.count == 2, parts[0].count <= 2 {
                let tail = String(parts[1]).trimmed
                if matches(tail, query: target) || tail.localizedCaseInsensitiveCompare(target) == .orderedSame {
                    return true
                }
            }
            // Also handle OCR gluing a single ASCII/symbol glyph directly before a >=2 CJK label (e.g. "d设置").
            let hasCJK = target.unicodeScalars.contains { $0.properties.isIdeographic }
            if hasCJK, trimmed.count == target.count + 1, let first = trimmed.first,
               !first.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                let tail = String(trimmed.dropFirst())
                if matches(tail, query: target) || tail.localizedCaseInsensitiveCompare(target) == .orderedSame {
                    return true
                }
            }
            // Also handle trailing unread/item count badges on the same row (e.g. "有旗标 1" -> "有旗标").
            if let lastSpace = trimmed.lastIndex(where: \.isWhitespace) {
                let head = String(trimmed[..<lastSpace]).trimmed
                let badge = String(trimmed[trimmed.index(after: lastSpace)...]).trimmed
                if !badge.isEmpty, badge.count <= 5, badge.allSatisfy(\.isNumber),
                   (matches(head, query: target) || head.localizedCaseInsensitiveCompare(target) == .orderedSame) {
                    return true
                }
            }
            return false
        }

        let exact = detected.filter { line in
            line.confidence >= 0.45 &&
            !isTrafficLightCorner(line.rect.center) &&
            (matches(line.value.lowercased(), query: target.lowercased()) ||
             line.value.trimmed.localizedCaseInsensitiveCompare(target) == .orderedSame)
        }
        let pool: [Line]
        if !exact.isEmpty {
            pool = exact
        } else {
            pool = detected.filter { line in
                line.confidence >= 0.5 &&
                !isTrafficLightCorner(line.rect.center) &&
                iconStrippedMatch(line.value)
            }
        }
        guard let first = pool.first else { return nil }
        if pool.count == 1 { return first.rect.center }
        // Accept multiple OCR fragments only if they refer to the exact same visual row/pill.
        let sameCluster = pool.dropFirst().allSatisfy {
            abs($0.rect.midY - first.rect.midY) <= 14 && abs($0.rect.midX - first.rect.midX) <= 36
        }
        guard sameCluster, let best = pool.max(by: { $0.confidence < $1.confidence }) else { return nil }
        return best.rect.center
    }
    static func contains(_ query:String,near point:CGPoint,in frame:Observation,inside area:CGRect?=nil) async -> Bool {
        let scope=region(around:point,in:frame.bounds).intersection(area ?? frame.bounds)
        let candidates=await lines(in:frame,region:scope).filter {
            abs($0.rect.midY-point.y)<min(18,area==nil ? 18:12) && $0.confidence>=0.5 &&
                matches($0.value,query:query)
        }
        if area != nil {
            // A result or suggestion in another row is not an input receipt.
            guard candidates.count==1,let line=candidates.first else {return false}
            return line.rect.insetBy(dx:-24,dy:-6).contains(point)
        }
        return !candidates.isEmpty
    }
}
