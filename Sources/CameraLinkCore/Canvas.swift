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
    public enum Aspect: String, Codable, CaseIterable, Sendable {
        case portrait9x16 = "9:16"
        case portrait4x5 = "4:5"
        case square = "1:1"
        case landscape16x9 = "16:9"
        case portrait3x4 = "3:4"
        /// Whatever the rotated sensor delivers (no crop).
        case native = "native"
        case custom = "custom"

        public var ratio: Double? {
            switch self {
            case .portrait9x16: 9.0 / 16.0
            case .portrait4x5: 4.0 / 5.0
            case .square: 1
            case .landscape16x9: 16.0 / 9.0
            case .portrait3x4: 3.0 / 4.0
            case .native, .custom: nil
            }
        }
        public var label: String {
            switch self {
            case .portrait9x16: "9:16"
            case .portrait4x5: "4:5"
            case .square: "1:1"
            case .landscape16x9: "16:9"
            case .portrait3x4: "3:4"
            case .native: "Full frame"
            case .custom: "Custom"
            }
        }
    }

    public var aspect: Aspect
    public var width: Int
    public var height: Int
    public var rotation: Int

    public init(aspect: Aspect, width: Int, height: Int, rotation: Int? = nil) {
        self.aspect = aspect
        // Encoders need even dimensions.
        self.width = max(2, width & ~1)
        self.height = max(2, height & ~1)
        self.rotation = rotation ?? (width > height ? 0 : 90)
    }

    public var isPortrait: Bool { height >= width }
    public var ratio: Double { Double(width) / Double(height) }

    public static let portrait1080 = Canvas(aspect: .portrait9x16, width: 1080, height: 1920)
    public static let portrait1440 = Canvas(aspect: .portrait9x16, width: 1440, height: 2560)
    public static let portrait2160 = Canvas(aspect: .portrait9x16, width: 2160, height: 3840)
    public static let feed4x5 = Canvas(aspect: .portrait4x5, width: 1080, height: 1350)
    public static let square1080 = Canvas(aspect: .square, width: 1080, height: 1080)
    public static let landscape1080 = Canvas(aspect: .landscape16x9, width: 1920, height: 1080)
    public static let landscape2160 = Canvas(aspect: .landscape16x9, width: 3840, height: 2160)

    public static let presets: [Canvas] = [.portrait1080, .portrait1440, .portrait2160, .feed4x5, .square1080, .landscape1080, .landscape2160]

    public var label: String { "\(aspect.label) · \(width)×\(height)" }

    /// Sensor short side needed to deliver this canvas without upscaling.
    public var requiredCaptureHeight: Int {
        let longSide = max(width, height)
        return longSide > 1920 ? 2160 : 1080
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

    /// True when the rotated capture can be encoded directly (no crop, no scale).
    public static func isPassthrough(source: IntSize, canvas: Canvas) -> Bool {
        let out = outputSize(source: source, canvas: canvas)
        return out == source
    }
}
