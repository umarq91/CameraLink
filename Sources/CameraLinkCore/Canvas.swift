import Foundation

/// The output canvas: what the encoded stream (and therefore the recording) looks like.
///
/// Three separate concepts, deliberately kept apart:
/// - `rotation` — how the capture connection rotates sensor pixels (0/90/180/270). 90 = phone mounted upright.
///   Rotation happens in the capture pipeline, producing physically portrait pixel buffers (not metadata).
/// - crop — a centered aspect-fill crop of the rotated frame, used only when the canvas aspect differs
///   from the rotated sensor aspect (e.g. 4:5 or 1:1 out of a 9:16 frame). Never stretches.
/// - `width`/`height` — the encoded size. Never larger than the cropped source (no upscaling).
public struct Canvas: Codable, Hashable, Sendable {
    /// A named shape. The canvas's real shape is always `width:height`; `aspect` is the label it was chosen by.
    public enum Aspect: String, Codable, CaseIterable, Sendable {
        // Vertical
        case portrait9x16 = "9:16"
        case portrait4x5 = "4:5"
        case portrait3x4 = "3:4"
        case portrait2x3 = "2:3"
        case square = "1:1"
        // Horizontal
        case landscape16x9 = "16:9"
        case landscape4x3 = "4:3"
        case landscape3x2 = "3:2"
        case landscape5x4 = "5:4"
        case landscape191 = "1.91:1"
        case cinema21x9 = "21:9"
        /// Whatever the rotated sensor delivers (no crop).
        case native = "native"
        /// Any W:H the user typed (the shape is width:height; `Canvas.ratioLabel` keeps what they typed).
        case custom = "custom"

        /// Width ÷ height.
        public var ratio: Double? {
            switch self {
            case .portrait9x16: 9.0 / 16.0
            case .portrait4x5: 4.0 / 5.0
            case .portrait3x4: 3.0 / 4.0
            case .portrait2x3: 2.0 / 3.0
            case .square: 1
            case .landscape16x9: 16.0 / 9.0
            case .landscape4x3: 4.0 / 3.0
            case .landscape3x2: 3.0 / 2.0
            case .landscape5x4: 5.0 / 4.0
            case .landscape191: 1.91
            case .cinema21x9: 21.0 / 9.0
            case .native, .custom: nil
            }
        }
        public var label: String {
            switch self {
            case .native: "Full frame"
            case .custom: "Custom"
            default: rawValue
            }
        }
        /// What it's typically for — shown next to the ratio in pickers.
        public var useCase: String {
            switch self {
            case .portrait9x16: "Reels · TikTok · Shorts"
            case .portrait4x5: "Instagram feed"
            case .portrait3x4: "Photo-style vertical"
            case .portrait2x3: "Pinterest"
            case .square: "Square feed"
            case .landscape16x9: "YouTube · HD/4K"
            case .landscape4x3: "Classic TV · slides"
            case .landscape3x2: "Photo-style horizontal"
            case .landscape5x4: "Near-square horizontal"
            case .landscape191: "LinkedIn · link previews"
            case .cinema21x9: "Cinematic widescreen"
            case .native, .custom: ""
            }
        }
        public static let vertical: [Aspect] = [.portrait9x16, .portrait4x5, .portrait3x4, .portrait2x3, .square]
        public static let horizontal: [Aspect] = [.landscape16x9, .landscape4x3, .landscape3x2, .landscape5x4, .landscape191, .cinema21x9, .square]

        /// A newer peer may send a shape this build doesn't know: treat it as custom (the size still says the shape).
        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Aspect(rawValue: raw) ?? .custom
        }
    }

    public enum Orientation: String, Codable, CaseIterable, Sendable {
        case vertical, horizontal
        public var label: String { self == .vertical ? "Vertical" : "Horizontal" }
    }

    public var aspect: Aspect
    public var width: Int
    public var height: Int
    public var rotation: Int
    /// For `.custom`: the ratio as the user typed it, e.g. "2.39:1". Optional so older messages still decode.
    public var ratioLabel: String?

    public init(aspect: Aspect, width: Int, height: Int, rotation: Int? = nil, ratioLabel: String? = nil) {
        self.aspect = aspect
        // Encoders need even dimensions.
        self.width = max(2, width & ~1)
        self.height = max(2, height & ~1)
        self.rotation = rotation ?? (width > height ? 0 : 90)
        self.ratioLabel = ratioLabel
    }

    public var isPortrait: Bool { height >= width }
    public var orientation: Orientation { width > height ? .horizontal : .vertical }
    public var ratio: Double { Double(width) / Double(height) }

    /// Resolution tiers, named by the short side of the frame they fit inside (1080 → within 1080×1920).
    public static let tiers = [720, 1080, 1440, 2160]

    /// The largest size with this shape that fits inside the tier's frame in the matching orientation
    /// (e.g. 21:9 at 1080 → 1920×822, 4:3 at 1080 → 1440×1080). Even dimensions; never empty.
    public static func fittedSize(ratio r: Double, tier: Int) -> IntSize {
        let r = min(max(r, 0.2), 5)
        let short = Double(tier), long = (Double(tier) * 16 / 9).rounded()
        var w: Double, h: Double
        if r >= 1 { w = min(long, short * r); h = w / r }      // horizontal (and square): box long × short
        else { h = min(long, short / r); w = h * r }            // vertical: box short × long
        // Nearest even number (encoders need even sizes), staying inside the box.
        func even(_ v: Double, max m: Double) -> Int { max(2, min(Int(m) & ~1, Int((v / 2).rounded()) * 2)) }
        return r >= 1 ? IntSize(width: even(w, max: long), height: even(h, max: short))
                      : IntSize(width: even(w, max: short), height: even(h, max: long))
    }

    /// A canvas for a named shape at a resolution tier.
    public static func make(_ aspect: Aspect, tier: Int) -> Canvas {
        guard let r = aspect.ratio else { return Canvas(aspect: aspect, width: 1080, height: 1920) }
        let s = fittedSize(ratio: r, tier: tier)
        return Canvas(aspect: aspect, width: s.width, height: s.height)
    }

    /// A canvas for any W:H the user typed (e.g. 2.39 : 1). Returns nil for nonsense (zero, negative, > 5:1).
    public static func custom(w: Double, h: Double, tier: Int) -> Canvas? {
        guard w > 0, h > 0, w.isFinite, h.isFinite else { return nil }
        let r = w / h
        guard r >= 0.2, r <= 5 else { return nil }
        // Snap to a named shape when the user typed one (e.g. 16:9) so labels and guides stay meaningful.
        if let named = Aspect.allCases.first(where: { a in a.ratio.map { abs($0 - r) < 0.002 } ?? false }) {
            return make(named, tier: tier)
        }
        let s = fittedSize(ratio: r, tier: tier)
        return Canvas(aspect: .custom, width: s.width, height: s.height, ratioLabel: "\(fmt(w)):\(fmt(h))")
    }

    /// The tier this canvas was made at (the short side of the box it fits in).
    public var tier: Int {
        let short = min(width, height), long = max(width, height)
        return Canvas.tiers.first { Double(short) <= Double($0) + 1 && Double(long) <= (Double($0) * 16 / 9).rounded() + 1 } ?? 2160
    }

    private static func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%g", (v * 100).rounded() / 100)
    }

    public static let portrait1080 = Canvas(aspect: .portrait9x16, width: 1080, height: 1920)
    public static let portrait1440 = Canvas(aspect: .portrait9x16, width: 1440, height: 2560)
    public static let portrait2160 = Canvas(aspect: .portrait9x16, width: 2160, height: 3840)
    public static let feed4x5 = Canvas(aspect: .portrait4x5, width: 1080, height: 1350)
    public static let square1080 = Canvas(aspect: .square, width: 1080, height: 1080)
    public static let landscape1080 = Canvas(aspect: .landscape16x9, width: 1920, height: 1080)
    public static let landscape2160 = Canvas(aspect: .landscape16x9, width: 3840, height: 2160)

    public static let presets: [Canvas] = [.portrait1080, .portrait1440, .portrait2160, .feed4x5, .square1080, .landscape1080, .landscape2160]

    /// "16:9", or what the user typed for a custom shape.
    public var ratioText: String { aspect == .custom ? (ratioLabel ?? "\(width):\(height)") : aspect.label }
    public var label: String { "\(ratioText) · \(width)×\(height)" }

    /// Sensor short side needed to deliver this canvas without upscaling.
    public var requiredCaptureHeight: Int {
        max(width, height) > 1920 || min(width, height) > 1080 ? 2160 : 1080
    }
}

public struct IntSize: Hashable, Sendable, Codable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
}

public struct IntRect: Hashable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) { self.x = x; self.y = y; self.width = width; self.height = height }
}

/// How the phone is held on the rig. `auto` follows the phone's real orientation (Apple's rotation coordinator),
/// so the picture is always upright; the others pin a rotation (e.g. for a rig where the phone lies flat).
public enum Mount: String, Codable, CaseIterable, Sendable {
    case auto, upright, sideways, sidewaysFlipped, upsideDown

    /// Rotation applied by the capture connection, or nil to follow the phone.
    public var fixedRotation: Int? {
        switch self {
        case .auto: nil
        case .upright: 90
        case .sideways: 0
        case .sidewaysFlipped: 180
        case .upsideDown: 270
        }
    }
    public var label: String {
        switch self {
        case .auto: "Auto (follow the phone)"
        case .upright: "Upright"
        case .sideways: "Sideways"
        case .sidewaysFlipped: "Sideways, flipped"
        case .upsideDown: "Upside down"
        }
    }
    public init(from decoder: Decoder) throws {
        self = Mount(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .auto
    }

    /// The rotation to use. `deviceAngle` is the phone's horizon-level angle (nil when unknown, e.g. the test
    /// sender): then auto assumes the phone is held the way the canvas is shaped.
    public func rotation(deviceAngle: Int?, canvas: Canvas) -> Int {
        if let fixed = fixedRotation { return fixed }
        if let a = deviceAngle { return Mount.snap(a) }
        return canvas.isPortrait ? 90 : 0
    }

    /// Nearest of 0/90/180/270.
    public static func snap(_ angle: Int) -> Int { ((Int((Double(angle) / 90).rounded()) * 90) % 360 + 360) % 360 }
    public static func isPortrait(rotation: Int) -> Bool { let r = snap(rotation); return r == 90 || r == 270 }
}

public enum CanvasGeometry {
    /// Size of the sensor frame after the capture connection rotates it.
    public static func rotatedSize(sensor: IntSize, rotation: Int) -> IntSize {
        let r = ((rotation % 360) + 360) % 360
        return (r == 90 || r == 270) ? IntSize(width: sensor.height, height: sensor.width) : sensor
    }

    /// Centered crop of `source` with the canvas aspect ratio (aspect-fill, never stretch).
    public static func cropRect(source: IntSize, canvas: Canvas) -> IntRect {
        if canvas.aspect == .native { return IntRect(x: 0, y: 0, width: source.width, height: source.height) }
        let target = canvas.ratio
        let srcRatio = Double(source.width) / Double(source.height)
        var w = source.width, h = source.height
        if srcRatio > target {
            w = Int((Double(source.height) * target).rounded()) & ~1
        } else if srcRatio < target {
            h = Int((Double(source.width) / target).rounded()) & ~1
        }
        return IntRect(x: ((source.width - w) / 2) & ~1, y: ((source.height - h) / 2) & ~1, width: w, height: h)
    }

    /// Final encoded size: the canvas size, clamped so we never upscale beyond the crop region.
    public static func outputSize(source: IntSize, canvas: Canvas) -> IntSize {
        let crop = cropRect(source: source, canvas: canvas)
        if canvas.aspect == .native { return IntSize(width: crop.width, height: crop.height) }
        if canvas.width <= crop.width && canvas.height <= crop.height {
            return IntSize(width: canvas.width, height: canvas.height)
        }
        let scale = min(Double(crop.width) / Double(canvas.width), Double(crop.height) / Double(canvas.height))
        return IntSize(width: Int(Double(canvas.width) * scale) & ~1, height: Int(Double(canvas.height) * scale) & ~1)
    }

    /// How much of the rotated frame's area the canvas keeps (1 = all of it). Low values mean the phone is held
    /// the "wrong" way for this canvas, e.g. 16:9 from an upright phone keeps ~32%.
    public static func coverage(source: IntSize, canvas: Canvas) -> Double {
        let crop = cropRect(source: source, canvas: canvas)
        return Double(crop.width * crop.height) / Double(max(1, source.width * source.height))
    }

    /// True when the rotated capture can be encoded directly (no crop, no scale).
    public static func isPassthrough(source: IntSize, canvas: Canvas) -> Bool {
        let out = outputSize(source: source, canvas: canvas)
        return out == source
    }
}

extension StreamConfig {
    /// The rotation the phone should capture with. A fixed mount always wins; Auto follows the phone, except that
    /// `heldRotation` (set while a take records) keeps the frame size from changing mid-take. An older Mac sends
    /// no mount: use the canvas's own rotation, as before.
    public func resolvedRotation(deviceAngle: Int?, heldRotation: Int? = nil) -> Int {
        guard let mount else { return canvas.rotation }
        if let fixed = mount.fixedRotation { return fixed }
        if let held = heldRotation { return held }
        return mount.rotation(deviceAngle: deviceAngle, canvas: canvas)
    }
}
