import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import CameraLinkCore

/// Hardware HEVC/H.264 encoder tuned for low latency (no B-frames, real-time, 1 s GOP).
/// `encode` may be called from any single serial queue; output arrives on VideoToolbox's queue.
public final class VideoEncoder {
    public struct Settings: Equatable {
        public var codec: VideoCodecName
        public var width: Int
        public var height: Int
        public var fps: Int
        public var bitrateKbps: Int
        public var hdr10: Bool
        public init(codec: VideoCodecName, width: Int, height: Int, fps: Int, bitrateKbps: Int, hdr10: Bool = false) {
            self.codec = codec; self.width = width; self.height = height; self.fps = fps; self.bitrateKbps = bitrateKbps; self.hdr10 = hdr10
        }
    }

    public let settings: Settings
    private var session: VTCompressionSession?
    private var forceKeyframe = true
    private let output: (CMSampleBuffer) -> Void
    private let lock = NSLock()

    public init(settings: Settings, output: @escaping (CMSampleBuffer) -> Void) throws {
        self.settings = settings
        self.output = output
        // iOS encoders are always hardware; on macOS insist on it (a software fallback could not keep up at 4K).
        #if os(macOS)
        let spec: [CFString: Any]? = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        #else
        let spec: [CFString: Any]? = nil
        #endif
        var s: VTCompressionSession?
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(settings.width), height: Int32(settings.height),
                                             codecType: settings.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                             encoderSpecification: spec as CFDictionary?, imageBufferAttributes: nil,
                                             compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                             compressionSessionOut: &s), "VTCompressionSessionCreate")
        session = s
        func set(_ key: CFString, _ value: Any) {
            let st = VTSessionSetProperty(s!, key: key, value: value as CFTypeRef)
            if st != noErr { Log.media.error("encoder property \(key as String) rejected: \(st)") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1.0)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, settings.fps)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps)
        if settings.codec == .hevc {
            set(kVTCompressionPropertyKey_ProfileLevel, settings.hdr10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
            set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        }
        applyBitrate(settings.bitrateKbps)
        try check(VTCompressionSessionPrepareToEncodeFrames(s!), "VTCompressionSessionPrepareToEncodeFrames")
    }

    deinit { invalidate() }

    public func invalidate() {
        lock.lock(); defer { lock.unlock() }
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    /// Change the target bitrate without restarting (adaptive Wi-Fi quality).
    public func applyBitrate(_ kbps: Int) {
        guard let s = session else { return }
        let bps = kbps * 1000
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // Hard cap at 1.5× average over 1 s keeps bursts within the link budget.
        let limits = [Double(bps) * 1.5 / 8, 1.0] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    public func requestKeyframe() { lock.lock(); forceKeyframe = true; lock.unlock() }

    public func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime = .invalid) {
        lock.lock()
        guard let s = session else { lock.unlock(); return }
        let key = forceKeyframe
        forceKeyframe = false
        lock.unlock()
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: duration,
                                                     frameProperties: props, infoFlagsOut: nil) { [output] status, _, sample in
            guard status == noErr, let sample else {
                if status != noErr { Log.media.error("encode callback error \(status)") }
                return
            }
            output(sample)
        }
        if status != noErr {
            Log.media.error("VTCompressionSessionEncodeFrame failed \(status)")
            requestKeyframe()
        }
    }
}

/// Hardware decoder producing BGRA IOSurface-backed pixel buffers (preview, virtual camera).
public final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var currentFormat: CMFormatDescription?
    private let output: (CVPixelBuffer, CMTime) -> Void
    public var pixelFormat: OSType

    public init(pixelFormat: OSType = kCVPixelFormatType_32BGRA, output: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.pixelFormat = pixelFormat
        self.output = output
    }

    deinit { invalidate() }

    public func invalidate() {
        if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
        currentFormat = nil
    }

    public func decode(_ sample: CMSampleBuffer) throws {
        guard let desc = CMSampleBufferGetFormatDescription(sample) else { return }
        if session == nil || !(currentFormat.map { CMFormatDescriptionEqual($0, otherFormatDescription: desc) } ?? false) {
            invalidate()
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                          kCVPixelBufferMetalCompatibilityKey: true]
            var s: VTDecompressionSession?
            try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: desc, decoderSpecification: nil,
                                                   imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                                   decompressionSessionOut: &s), "VTDecompressionSessionCreate")
            VTSessionSetProperty(s!, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            session = s
            currentFormat = desc
        }
        var flags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: &flags) { [output] status, _, image, pts, _ in
            guard status == noErr, let image else { return }
            output(image, pts)
        }
        if status == kVTInvalidSessionErr { invalidate() }
        try check(status, "VTDecompressionSessionDecodeFrame")
    }
}

/// GPU crop + scale from the rotated camera frame to the output canvas (VTPixelTransferSession).
/// Used only when the canvas differs from the capture size; otherwise frames go straight to the encoder.
public final class FrameTransformer {
    private var session: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolKey: (Int, Int, OSType)?

    public init() throws {
        var s: VTPixelTransferSession?
        try check(VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s), "VTPixelTransferSessionCreate")
        VTSessionSetProperty(s!, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_CropSourceToCleanAperture)
        session = s
    }

    deinit { if let s = session { VTPixelTransferSessionInvalidate(s) } }

    public func transform(_ src: CVPixelBuffer, crop: IntRect, output: IntSize) throws -> CVPixelBuffer {
        let fmt = CVPixelBufferGetPixelFormatType(src)
        if poolKey.map({ $0 != (output.width, output.height, fmt) }) ?? true {
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: fmt, kCVPixelBufferWidthKey: output.width,
                                          kCVPixelBufferHeightKey: output.height,
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            var p: CVPixelBufferPool?
            try check(CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p), "CVPixelBufferPoolCreate")
            pool = p; poolKey = (output.width, output.height, fmt)
        }
        var dst: CVPixelBuffer?
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &dst), "CVPixelBufferPoolCreatePixelBuffer")
        // Clean aperture offsets are measured from the buffer centre.
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        let aperture: [CFString: Any] = [
            kCVImageBufferCleanApertureWidthKey: crop.width,
            kCVImageBufferCleanApertureHeightKey: crop.height,
            kCVImageBufferCleanApertureHorizontalOffsetKey: Double(crop.x) + Double(crop.width) / 2 - Double(w) / 2,
            kCVImageBufferCleanApertureVerticalOffsetKey: Double(crop.y) + Double(crop.height) / 2 - Double(h) / 2,
        ]
        CVBufferSetAttachment(src, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldNotPropagate)
        try check(VTPixelTransferSessionTransferImage(session!, from: src, to: dst!), "VTPixelTransferSessionTransferImage")
        CVBufferRemoveAttachment(src, kCVImageBufferCleanApertureKey)
        return dst!
    }
}
