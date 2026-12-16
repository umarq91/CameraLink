import CoreImage
import CoreVideo
import Metal
import Vision
import os

/// Subtle, face-only skin smoothing applied on the phone before encoding (so preview, recording and OBS all get it).
///
/// How it stays invisible:
/// - Only inside detected faces (Vision, ~6×/s, positions eased so the mask never jumps), feathered at the edges.
/// - Only on skin-coloured, mid-brightness pixels — eyes, brows, lashes, beard, lips, hair and background keep full detail.
/// - The smoothing itself is edge-preserving (blur at low resolution, then guided upsample against the original),
///   so blemishes and uneven tone soften while the face's contours and real edges stay sharp.
/// - It's blended at partial strength, so pores and texture remain — no "plastic" look.
final class SkinSmoother: @unchecked Sendable {
    private let context: CIContext
    /// RGB → "how much this pixel looks like skin" (0…1), as a 3D lookup table.
    private let skinCube: CIFilter
    private let lock = NSLock()
    private var strength: Double = 0
    private var pool: CVPixelBufferPool?
    private var poolKey: (OSType, Int, Int) = (0, 0, 0)

    // Face tracking (normalized rects, origin bottom-left like Core Image).
    private let visionQueue = DispatchQueue(label: "camlink.faces", qos: .userInitiated)
    private var detecting = false
    private var lastDetect = CFAbsoluteTime(0)
    private var targetFaces: [CGRect] = []
    private var shownFaces: [CGRect] = []
    private var presence: Double = 0      // 0…1, fades the effect in/out when a face appears/leaves
    private var lastSeenFace = CFAbsoluteTime(0)

    init() {
        let device = MTLCreateSystemDefaultDevice()
        context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false, .name: "skin"]) }
            ?? CIContext(options: [.cacheIntermediates: false])
        skinCube = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": Self.cubeSize,
            "inputCubeData": Self.makeSkinCube(),
            "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!,
        ])!
    }

    /// 0 = off, 1 = strongest (still natural). The UI keeps this around 0.3–0.6.
    func setStrength(_ s: Double) { lock.lock(); strength = min(1, max(0, s)); lock.unlock() }
    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return strength > 0.001 }

    /// Returns a new, smoothed buffer — or the input unchanged when off or no face is in view.
    func process(_ src: CVPixelBuffer) -> CVPixelBuffer {
        lock.lock(); let s = strength; lock.unlock()
        guard s > 0.001 else { return src }
        detectFacesIfDue(src)

        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        // Ease face boxes toward the latest detection and fade presence in/out.
        if targetFaces.isEmpty {
            if now - lastSeenFace > 0.4 { presence = max(0, presence - 0.08) }
        } else {
            presence = min(1, presence + 0.1)
            if shownFaces.count != targetFaces.count { shownFaces = targetFaces }
            else { shownFaces = zip(shownFaces, targetFaces).map { lerp($0, $1, 0.35) } }
        }
        let faces = shownFaces, fade = presence
        lock.unlock()
        guard fade > 0.01, !faces.isEmpty else { return src }

        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        let original = CIImage(cvPixelBuffer: src)
        let extent = original.extent

        // Edge-preserving smooth: small blurred copy, upsampled guided by the full-res original.
        let factor = min(0.5, 270.0 / Double(min(w, h)))                       // ≈270 px across the short side
        let small = original.transformed(by: .init(scaleX: factor, y: factor))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 1.6)
            .cropped(to: extent.applying(.init(scaleX: factor, y: factor)))
        let smooth = original.applyingFilter("CIEdgePreserveUpsampleFilter", parameters: [
            "inputSmallImage": small, "inputSpatialSigma": 3.0, "inputLumaSigma": 0.11,
        ])

        // Feathered elliptical face regions (forehead included).
        var region = CIImage(color: .black).cropped(to: extent)
        for f in faces {
            let r = CGRect(x: f.minX * Double(w), y: f.minY * Double(h), width: f.width * Double(w), height: f.height * Double(h))
            let center = CGPoint(x: r.midX, y: r.midY + r.height * 0.12)
            let radius = r.width * 0.62
            let ellipse = CIImage.radialGradient(center: .zero, inner: radius * 0.6, outer: radius)
                .transformed(by: CGAffineTransform(scaleX: 1, y: 1.45).concatenating(.init(translationX: center.x, y: center.y)))
            region = ellipse.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: region])
        }
        region = region.cropped(to: extent)

        // mask = skin-likeness × face region × strength
        skinCube.setValue(original, forKey: kCIInputImageKey)
        guard let skin = skinCube.outputImage else { return src }
        let k = CGFloat(s * fade)
        let mask = skin.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: region])
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        let blended = smooth.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: original, kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
        guard let dst = makeBuffer(like: src) else { return src }
        let cs = CVBufferCopyAttachments(src, .shouldPropagate)
            .flatMap { CVImageBufferCreateColorSpaceFromAttachments($0)?.takeRetainedValue() }
            ?? CGColorSpace(name: CGColorSpace.itur_709)!
        context.render(blended, to: dst, bounds: extent, colorSpace: cs)
        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    // MARK: Skin lookup table

    private static let cubeSize = 32

    /// Soft skin cluster in YCbCr (gamma-encoded sRGB), covering light to dark skin tones with feathered edges,
    /// excluding dark detail (hair, beard, brows, lashes) and blown highlights. Output is grey (mask in RGB).
    private static func makeSkinCube() -> Data {
        func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
            let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t)
        }
        let n = cubeSize
        var data = [Float](repeating: 0, count: n * n * n * 4)
        var i = 0
        for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {     // red changes fastest
            let r = Double(ri) / Double(n - 1), g = Double(gi) / Double(n - 1), b = Double(bi) / Double(n - 1)
            let y = 0.299 * r + 0.587 * g + 0.114 * b
            let cb = (b - y) * 0.564, cr = (r - y) * 0.713
            var v = smoothstep(0.015, 0.05, cr) * (1 - smoothstep(0.18, 0.24, cr))
                  * smoothstep(-0.20, -0.14, cb) * (1 - smoothstep(0.03, 0.07, cb))
            v *= smoothstep(0.12, 0.26, y) * (1 - smoothstep(0.93, 0.99, y))
            let f = Float(v)
            data[i] = f; data[i + 1] = f; data[i + 2] = f; data[i + 3] = 1
            i += 4
        }}}
        return data.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: Faces

    /// Tests only: pretend Vision found these faces (normalized, origin bottom-left).
    func setFacesForTesting(_ f: [CGRect]) {
        lock.lock(); targetFaces = f; shownFaces = f; presence = 1; lastSeenFace = CFAbsoluteTimeGetCurrent(); lastDetect = .infinity; lock.unlock()
    }

    private func detectFacesIfDue(_ pb: CVPixelBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard !detecting, now - lastDetect > 0.16 else { lock.unlock(); return }
        detecting = true; lastDetect = now
        lock.unlock()
        visionQueue.async { [self] in
            let req = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up).perform([req])
            let faces = (req.results ?? []).filter { $0.confidence > 0.5 }.map(\.boundingBox)
            lock.lock()
            targetFaces = faces
            if !faces.isEmpty { lastSeenFace = CFAbsoluteTimeGetCurrent() }
            detecting = false
            lock.unlock()
        }
    }

    private func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        // Big jumps (a different face, a cut) snap; small movements glide.
        if abs(a.midX - b.midX) > 0.25 || abs(a.midY - b.midY) > 0.25 { return b }
        return CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
                      width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }

    // MARK: Buffers

    private func makeBuffer(like src: CVPixelBuffer) -> CVPixelBuffer? {
        let key = (CVPixelBufferGetPixelFormatType(src), CVPixelBufferGetWidth(src), CVPixelBufferGetHeight(src))
        if pool == nil || poolKey != key {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: key.0,
                kCVPixelBufferWidthKey as String: key.1, kCVPixelBufferHeightKey as String: key.2,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &p)
            pool = p; poolKey = key
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }
}

private extension CIImage {
    static func radialGradient(center: CGPoint, inner: Double, outer: Double) -> CIImage {
        CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(cgPoint: center), "inputRadius0": inner, "inputRadius1": outer,
            "inputColor0": CIColor.white, "inputColor1": CIColor.black,
        ])!.outputImage!
    }
}
