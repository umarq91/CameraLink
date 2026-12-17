import Foundation
import CameraLinkCore

/// Orientation / shape / resolution choices for the output canvas, and the "phone held the wrong way" check.
extension AppModel {
    /// The two numbers of the current shape, e.g. (16, 9) or (2.39, 1).
    var shapeParts: (w: Double, h: Double) {
        let c = config.canvas
        let text = c.aspect == .custom ? (c.ratioLabel ?? "") : c.aspect.rawValue
        let parts = text.split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 && parts[0] > 0 && parts[1] > 0 ? (parts[0], parts[1]) : (Double(c.width), Double(c.height))
    }

    func setShape(_ aspect: Canvas.Aspect) {
        config.canvas = Canvas.make(aspect, tier: config.canvas.tier)
    }

    /// Any W:H ratio. Returns false for nonsense (zero, or wider than 5:1).
    @discardableResult
    func setCustomShape(w: Double, h: Double) -> Bool {
        guard let c = Canvas.custom(w: w, h: h, tier: config.canvas.tier) else { return false }
        config.canvas = c
        return true
    }

    func setTier(_ tier: Int) {
        let p = shapeParts
        config.canvas = config.canvas.aspect == .custom
            ? (Canvas.custom(w: p.w, h: p.h, tier: tier) ?? config.canvas)
            : Canvas.make(config.canvas.aspect, tier: tier)
        // 1440 and 4K canvases need the 4K sensor mode to avoid upscaling.
        if config.canvas.requiredCaptureHeight > config.captureHeight { config.captureHeight = config.canvas.requiredCaptureHeight }
    }

    /// Turn the canvas: 9:16 ↔ 16:9, 4:5 ↔ 5:4, 2.39:1 ↔ 1:2.39. Square goes to the usual shape of that orientation.
    func setOrientation(_ o: Canvas.Orientation) {
        let c = config.canvas
        if c.width == c.height {
            if o == .horizontal { setShape(.landscape16x9) } else { setShape(.portrait9x16) }
            return
        }
        guard c.orientation != o else { return }
        let p = shapeParts
        if !setCustomShape(w: p.h, h: p.w) { setShape(o == .horizontal ? .landscape16x9 : .portrait9x16) }
    }

    var mount: Mount { config.mount ?? .auto }

    /// Sensor size for the current capture mode.
    var sensorSize: IntSize { effectiveConfig.captureHeight >= 2160 ? IntSize(width: 3840, height: 2160) : IntSize(width: 1920, height: 1080) }

    /// The rotation the phone reports, or our best guess before it has said.
    var phoneRotation: Int { status?.rotation ?? mount.rotation(deviceAngle: nil, canvas: config.canvas) }

    /// Set when the phone is held (or mounted) the wrong way for the canvas, so most of the picture is cropped away.
    var orientationWarning: String? {
        guard let st = status, let rot = st.rotation else { return nil }
        let c = effectiveConfig
        let rotated = CanvasGeometry.rotatedSize(sensor: sensorSize, rotation: rot)
        let coverage = CanvasGeometry.coverage(source: rotated, canvas: c.canvas)
        guard coverage < 0.5 else { return nil }
        let need = c.canvas.isPortrait ? "upright" : "sideways"
        let used = "only \(Int((coverage * 100).rounded()))% of the camera picture is used"
        if mount == .auto {
            if recorder.state != .idle, let d = st.deviceRotation, Mount.isPortrait(rotation: d) == c.canvas.isPortrait {
                return "Orientation is locked while recording — it switches after this take"
            }
            return "\(c.canvas.ratioText) wants the phone \(need) — turn it and the picture follows (\(used))"
        }
        return "Phone mount is “\(mount.label)”, but \(c.canvas.ratioText) wants the phone \(need) — \(used)"
    }
}
