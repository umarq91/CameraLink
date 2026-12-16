import Foundation
import CoreVideo
import CoreGraphics
import CoreText

/// Renders an orientation-revealing test card into BGRA pixel buffers: an "UP" arrow at the top,
/// colour bars, a 9:16 safe frame, a moving sweep (shows dropped frames/latency) and a frame counter.
/// Used by the `camlink-sim` sender and by tests. Not a substitute for the camera — a measurement tool.
public final class TestPattern {
    public let width: Int
    public let height: Int
    private var pool: CVPixelBufferPool?

    public init(width: Int, height: Int) {
        self.width = width; self.height = height
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                      kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    public func frame(index: Int, label: String = "CameraLink test sender", hostTimeNanos: Int64) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        // CoreGraphics origin is bottom-left; flip so y grows downward like the video frame.
        ctx.translateBy(x: 0, y: CGFloat(height)); ctx.scaleBy(x: 1, y: -1)
        let W = CGFloat(width), H = CGFloat(height)
        ctx.setFillColor(CGColor(gray: 0.12, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

        let bars: [(CGFloat, CGFloat, CGFloat)] = [(1,1,1),(1,1,0),(0,1,1),(0,1,0),(1,0,1),(1,0,0),(0,0,1)]
        let barW = W / CGFloat(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(red: c.0 * 0.75, green: c.1 * 0.75, blue: c.2 * 0.75, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(i) * barW, y: H * 0.42, width: barW + 1, height: H * 0.16))
        }
        // Up arrow (orientation check).
        ctx.setFillColor(CGColor(red: 1, green: 0.27, blue: 0.2, alpha: 1))
        ctx.beginPath()
        ctx.move(to: CGPoint(x: W / 2, y: H * 0.05))
        ctx.addLine(to: CGPoint(x: W / 2 + W * 0.12, y: H * 0.15))
        ctx.addLine(to: CGPoint(x: W / 2 - W * 0.12, y: H * 0.15))
        ctx.closePath(); ctx.fillPath()
        ctx.fill(CGRect(x: W / 2 - W * 0.03, y: H * 0.15, width: W * 0.06, height: H * 0.08))

        // Border = exact frame edge (catches cropping/stretching).
        ctx.setStrokeColor(CGColor(red: 0.2, green: 0.9, blue: 0.4, alpha: 1)); ctx.setLineWidth(6)
        ctx.stroke(CGRect(x: 3, y: 3, width: W - 6, height: H - 6))
        // Circle must stay round — any stretch shows as an ellipse.
        let d = min(W, H) * 0.5
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.9)); ctx.setLineWidth(4)
        ctx.strokeEllipse(in: CGRect(x: (W - d) / 2, y: H * 0.62, width: d, height: d))

        // Moving sweep: one full traverse per second at 30 fps.
        let x = CGFloat(index % 30) / 30 * W
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: x, y: H * 0.6, width: 8, height: H * 0.015))

        draw(text: "\(width)×\(height)", at: CGPoint(x: W * 0.06, y: H * 0.29), size: W * 0.09, in: ctx)
        draw(text: String(format: "frame %06d", index), at: CGPoint(x: W * 0.06, y: H * 0.35), size: W * 0.06, in: ctx)
        draw(text: label, at: CGPoint(x: W * 0.06, y: H * 0.975), size: W * 0.035, in: ctx)
        return pb
    }

    private func draw(text: String, at p: CGPoint, size: CGFloat, in ctx: CGContext) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font,
                                                    .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.saveGState()
        // Undo the flip locally so glyphs are upright.
        ctx.textMatrix = .identity
        ctx.translateBy(x: p.x, y: p.y); ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
