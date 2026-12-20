import AppKit
import CoreGraphics
import Foundation

let iconset = URL(fileURLWithPath: ".build/AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

for point in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = point * scale
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setAllowsAntialiasing(true)
        c.setShouldAntialias(true)
        // Flip to top-left 512x512 coordinate space matching Resources/AirCue.svg
        c.translateBy(x: 0, y: CGFloat(size))
        c.scaleBy(x: CGFloat(size) / 512.0, y: -CGFloat(size) / 512.0)

        let box = CGPath(roundedRect: CGRect(x: 32, y: 32, width: 448, height: 448),
                         cornerWidth: 108, cornerHeight: 108, transform: nil)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -CGFloat(size) * 0.015), blur: CGFloat(size) * 0.035,
                    color: CGColor(gray: 0, alpha: 0.28))
        c.addPath(box)
        c.setFillColor(CGColor(red: 0.09, green: 0.095, blue: 0.106, alpha: 1))
        c.fillPath()
        c.restoreGState()

        c.saveGState()
        c.addPath(box)
        c.clip()
        let bg = CGGradient(colorsSpace: cs, colors: [
            CGColor(red: 0.153, green: 0.161, blue: 0.180, alpha: 1),
            CGColor(red: 0.090, green: 0.094, blue: 0.106, alpha: 1),
            CGColor(red: 0.055, green: 0.059, blue: 0.071, alpha: 1)
        ] as CFArray, locations: [0, 0.52, 1])!
        c.drawLinearGradient(bg, start: CGPoint(x: 64, y: 36), end: CGPoint(x: 448, y: 476), options: [.drawsAfterEndLocation])

        // Subtle inner rim
        let rim = CGPath(roundedRect: CGRect(x: 33.5, y: 33.5, width: 445, height: 445),
                         cornerWidth: 106.5, cornerHeight: 106.5, transform: nil)
        c.addPath(rim)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.18))
        c.setLineWidth(3)
        c.strokePath()

        // Balanced dual acoustic arcs (Air) floating cleanly in bottom-right pocket
        c.setLineCap(.round)
        c.addArc(center: CGPoint(x: 288, y: 272), radius: 78, startAngle: 0.14, endAngle: 1.44, clockwise: false)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.52))
        c.setLineWidth(17)
        c.strokePath()

        c.addArc(center: CGPoint(x: 288, y: 272), radius: 132, startAngle: 0.16, endAngle: 1.28, clockwise: false)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.22))
        c.setLineWidth(16)
        c.strokePath()

        // Sculpted rounded pointer (Cue)
        let pointer = CGMutablePath()
        pointer.move(to: CGPoint(x: 146, y: 130))
        pointer.addCurve(to: CGPoint(x: 178, y: 112), control1: CGPoint(x: 146, y: 113), control2: CGPoint(x: 164, y: 104))
        pointer.addLine(to: CGPoint(x: 340, y: 208))
        pointer.addCurve(to: CGPoint(x: 336, y: 244), control1: CGPoint(x: 354, y: 216), control2: CGPoint(x: 352, y: 238))
        pointer.addLine(to: CGPoint(x: 258, y: 271))
        pointer.addCurve(to: CGPoint(x: 242, y: 287), control1: CGPoint(x: 251, y: 274), control2: CGPoint(x: 245, y: 280))
        pointer.addLine(to: CGPoint(x: 214, y: 366))
        pointer.addCurve(to: CGPoint(x: 178, y: 368), control1: CGPoint(x: 208, y: 382), control2: CGPoint(x: 186, y: 383))
        pointer.addLine(to: CGPoint(x: 146, y: 144))
        pointer.closeSubpath()

        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -CGFloat(size) * 0.018), blur: CGFloat(size) * 0.04,
                    color: CGColor(gray: 0, alpha: 0.45))
        c.addPath(pointer)
        c.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.985, alpha: 1))
        c.fillPath()
        c.restoreGState()

        c.restoreGState()

        let cg = c.makeImage()!
        let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
        let name = "icon_\(point)x\(point)\(scale == 2 ? "@2x" : "").png"
        try png.write(to: iconset.appendingPathComponent(name))
    }
}
