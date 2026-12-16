import Foundation
import CoreVideo
import Vision

/// Lightweight creator aids computed off the decoded preview frames at ~3 Hz:
/// exposure (clipped highlights / crushed shadows / mean level) and, optionally, face position for the
/// framing assistant. Never touches the recording path.
final class FrameAnalyzer: @unchecked Sendable {
    struct Result: Equatable {
        var meanLuma: Double = 0.5
        var clippedFraction: Double = 0
        var crushedFraction: Double = 0
        /// Normalized face rect, origin top-left.
        var face: CGRect?
        var exposureWarning: String? {
            if clippedFraction > 0.04 { return "Highlights clipping" }
            if crushedFraction > 0.25 { return "Underexposed" }
            if meanLuma > 0.82 { return "Overexposed" }
            if meanLuma < 0.18 { return "Too dark" }
            return nil
        }
    }

    var faceDetection = true
    var onResult: ((Result) -> Void)?
    private let queue = DispatchQueue(label: "camlink.analyzer", qos: .utility)
    private var busy = false
    private var last = Date.distantPast
    private let lock = NSLock()

    func submit(_ pb: CVPixelBuffer) {
        lock.lock()
        guard !busy, Date().timeIntervalSince(last) > 0.33 else { lock.unlock(); return }
        busy = true; last = Date()
        lock.unlock()
        queue.async { [self] in
            var r = exposure(pb)
            if faceDetection { r.face = detectFace(pb) }
            onResult?(r)
            lock.lock(); busy = false; lock.unlock()
        }
    }

    private func exposure(_ pb: CVPixelBuffer) -> Result {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA else { return Result() }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return Result() }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        var sum = 0.0, clipped = 0, crushed = 0, n = 0
        for y in stride(from: 0, to: h, by: 8) {
            let row = base + y * bpr
            for x in stride(from: 0, to: w, by: 8) {
                let p = row + x * 4
                let l = 0.0722 * Double(p[0]) + 0.7152 * Double(p[1]) + 0.2126 * Double(p[2])  // BGRA, Rec.709
                sum += l
                if l > 250 { clipped += 1 } else if l < 6 { crushed += 1 }
                n += 1
            }
        }
        guard n > 0 else { return Result() }
        return Result(meanLuma: sum / Double(n) / 255, clippedFraction: Double(clipped) / Double(n), crushedFraction: Double(crushed) / Double(n))
    }

    private func detectFace(_ pb: CVPixelBuffer) -> CGRect? {
        let req = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up).perform([req]) } catch { return nil }
        guard let face = req.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return nil }
        let b = face.boundingBox  // Vision: origin bottom-left
        return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }
}
