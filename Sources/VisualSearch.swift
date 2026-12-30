import CoreGraphics
import CoreText
import Foundation
import Vision

/// Local fallback for an editor without an AX value. Recognition never leaves
/// this process. Return only geometry or the comparison result, not UI text.
enum VisualSearch {
    struct Line {
        let value:String
        let rect:CGRect
        let confidence:Float
        // Only the transient, foreground annotation request asks for character geometry.
        var candidate: VNRecognizedText? = nil

        func bounds(of range: Range<String.Index>, in display: CGRect) -> CGRect? {
            if range == value.startIndex..<value.endIndex { return rect }
            guard let candidate, candidate.string == value,
                  let box = try? candidate.boundingBox(for: range)?.boundingBox else { return nil }
            return CGRect(x: display.minX + display.width * box.minX, y: display.minY + display.height * (1 - box.maxY),
                          width: display.width * box.width, height: display.height * box.height)
        }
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
    // this out of the input path. A blank image may skip the recognition
    // stage entirely. Render only a small local sample, without screen access.
    private static let preheat:Void = {
        recognition.async {
            guard let ctx=CGContext(data:nil,width:384,height:96,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else {return}
            ctx.setFillColor(gray:1,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:384,height:96))
            let sample = NSAttributedString(string:"文字 Aa 123", attributes:[
                NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName("Helvetica" as CFString,40,nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor.black])
            ctx.textPosition = CGPoint(x:24,y:28)
            CTLineDraw(CTLineCreateWithAttributedString(sample),ctx)
            guard let image=ctx.makeImage() else {return}
            try? VNImageRequestHandler(cgImage:image,options:[:]).perform([request(height:96)])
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
        private var completion: CheckedContinuation<[Line]?, Never>?
        private var finished = false
        func begin(_ continuation: CheckedContinuation<[Line]?, Never>) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                completion = continuation
                return true
            }
        }
        var pending: Bool { lock.withLock { completion != nil } }
        func finish(_ result: [Line]?) {
            let callback = lock.withLock {
                finished = true
                defer { completion = nil }
                return completion
            }
            callback?.resume(returning: result)
        }
    }
    // A cold Vision request may keep running after the caller no longer
    // needs it. Never block the speech queue or start stale queued requests.
    static func lineCount(in frame:Observation) async -> Int {
        // Diagnostic only. Do not return or persist any recognized strings.
        await lines(in:frame,region:frame.bounds,timeout:2200).count
    }
    // Do not place a full-page read in front of a latency-sensitive editor check.
    private static let annotationQueue = DispatchQueue(label: "com.aircue.mac.circle.ocr", qos: .userInitiated)
    static func lines(in frame:Observation,region:CGRect,timeout:Int=650, characterBounds: Bool = false) async -> [Line] {
        await read(in: frame, region: region, timeout: timeout, characterBounds: characterBounds) ?? []
    }

    // Distinguish an image with no words from an unsuccessful inspection.
    // A failed inspection cannot validate even an icon-only proposal.
    static func annotationLines(in frame: Observation) async -> [Line]? {
        await read(in: frame, region: frame.bounds, timeout: 25_000, characterBounds: true)
    }

    private static func read(in frame: Observation, region: CGRect, timeout: Int, characterBounds: Bool) async -> [Line]? {
        guard !Task.isCancelled, !frame.ax.secure else { return nil }
        let job = Attempt()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard job.begin(continuation) else { continuation.resume(returning: nil); return }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(timeout)) {
                    job.finish(nil)
                }
                let queue = characterBounds ? annotationQueue : recognition
                queue.async {
                    guard job.pending else { return }
                    job.finish(recognize(in: frame, region: region, characterBounds: characterBounds, isPending: { job.pending }))
                }
            }
        } onCancel: { job.finish(nil) }
    }
    private static func recognize(in frame:Observation,region:CGRect, characterBounds: Bool, isPending: () -> Bool) -> [Line]? {
        guard isPending(),!frame.ax.secure,!region.isEmpty,!region.isNull else {return nil}
        let image=frame.picture.image
        let sx=CGFloat(image.width)/frame.bounds.width,sy=CGFloat(image.height)/frame.bounds.height
        let box=CGRect(x:(region.minX-frame.bounds.minX)*sx,y:(region.minY-frame.bounds.minY)*sy,
                       width:region.width*sx,height:region.height*sy).integral
        guard let crop=image.cropping(to:box),crop.width>10,crop.height>8 else {return nil}
        let req=request(height:region.height)
        let handler=VNImageRequestHandler(cgImage:crop,options:[:])
        do {try handler.perform([req])} catch {return nil}
        guard isPending(), let results = req.results else {return nil}
        return results.compactMap { item in
            guard let t=item.topCandidates(1).first,t.confidence>=0.3 else {return nil}
            let r=item.boundingBox
            return Line(value:t.string,rect:CGRect(x:region.minX+region.width*r.minX,
                        y:region.minY+region.height*(1-r.maxY),
                        width:region.width*r.width,height:region.height*r.height),confidence:t.confidence,
                        candidate: characterBounds ? t : nil)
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
