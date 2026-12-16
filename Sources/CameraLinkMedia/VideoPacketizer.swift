import Foundation
import CoreMedia
@_exported import CameraLinkCore

public enum MediaError: Error, CustomStringConvertible {
    case osStatus(String, OSStatus)
    case invalid(String)
    public var description: String {
        switch self {
        case .osStatus(let what, let s): "\(what) failed (OSStatus \(s))"
        case .invalid(let s): s
        }
    }
}

@inline(__always) func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw MediaError.osStatus(what(), status) }
}

/// Encoder output (compressed CMSampleBuffer) → wire packets. Emits a format packet whenever the
/// parameter sets change. Not thread-safe; use from the encoder's output queue.
public struct VideoPacketizer {
    private var lastFormat: VideoFormatPacket?
    public var stream: UInt8
    public init(stream: UInt8 = 0) { self.stream = stream }

    public mutating func reset() { lastFormat = nil }

    public mutating func packets(from sample: CMSampleBuffer) throws -> (format: VideoFormatPacket?, frame: VideoFramePacket) {
        guard let desc = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { throw MediaError.invalid("sample without format/data") }
        let format = try Self.formatPacket(desc, stream: stream)
        var newFormat: VideoFormatPacket?
        if format != lastFormat { newFormat = format; lastFormat = format }

        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { raw in
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!), "CMBlockBufferCopyDataBytes")
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let dur = CMSampleBufferGetDuration(sample)
        let frame = VideoFramePacket(stream: stream, isKeyframe: sample.isKeyframe, ptsNanos: HostClock.nanos(pts),
                                     durationNanos: dur.isValid ? HostClock.nanos(dur) : 0, data: data)
        return (newFormat, frame)
    }

    static func formatPacket(_ desc: CMFormatDescription, stream: UInt8) throws -> VideoFormatPacket {
        let subtype = CMFormatDescriptionGetMediaSubType(desc)
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        let codec: VideoCodec
        switch subtype {
        case kCMVideoCodecType_HEVC: codec = .hevc
        case kCMVideoCodecType_H264: codec = .h264
        default: throw MediaError.invalid("unsupported codec \(subtype)")
        }
        var sets: [Data] = []
        var count = 0
        let getter: (Int, UnsafeMutablePointer<UnsafePointer<UInt8>?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int>?) -> OSStatus = { i, ptr, size, cnt in
            codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, parameterSetIndex: i, parameterSetPointerOut: ptr, parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: i, parameterSetPointerOut: ptr, parameterSetSizeOut: size, parameterSetCountOut: cnt, nalUnitHeaderLengthOut: nil)
        }
        var p: UnsafePointer<UInt8>?
        var size = 0
        try check(getter(0, &p, &size, &count), "get parameter set count")
        for i in 0..<count {
            try check(getter(i, &p, &size, nil), "get parameter set \(i)")
            sets.append(Data(bytes: p!, count: size))
        }
        return VideoFormatPacket(stream: stream, codec: codec, width: UInt32(dims.width), height: UInt32(dims.height), parameterSets: sets)
    }
}

/// Wire packets → compressed CMSampleBuffers (for decode and passthrough recording).
public struct VideoDepacketizer {
    public private(set) var formatDescription: CMVideoFormatDescription?
    public private(set) var format: VideoFormatPacket?
    public init() {}

    public mutating func apply(_ f: VideoFormatPacket) throws {
        guard f != format else { return }
        formatDescription = try Self.makeFormatDescription(f)
        format = f
    }

    /// - Parameter mapTime: converts sender ns timestamps into the local timeline (clock-sync).
    public func sampleBuffer(_ frame: VideoFramePacket, mapTime: (Int64) -> Int64 = { $0 }) throws -> CMSampleBuffer {
        guard let desc = formatDescription else { throw MediaError.invalid("frame before format") }
        var block: CMBlockBuffer?
        let len = frame.data.count
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len,
                                                     blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                     dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block), "CMBlockBufferCreate")
        try frame.data.withUnsafeBytes { raw in
            try check(CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: len), "CMBlockBufferReplaceDataBytes")
        }
        var timing = CMSampleTimingInfo(duration: frame.durationNanos > 0 ? HostClock.time(frame.durationNanos) : .invalid,
                                        presentationTimeStamp: HostClock.time(mapTime(frame.ptsNanos)),
                                        decodeTimeStamp: .invalid)
        var sizes = [len]
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: desc, sampleCount: 1,
                                            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                            sampleSizeArray: &sizes, sampleBufferOut: &sample), "CMSampleBufferCreateReady")
        if !frame.isKeyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample!
    }

    static func makeFormatDescription(_ f: VideoFormatPacket) throws -> CMVideoFormatDescription {
        guard !f.parameterSets.isEmpty else { throw MediaError.invalid("no parameter sets") }
        let datas = f.parameterSets
        var desc: CMFormatDescription?
        // Keep the bytes alive while CoreMedia copies them.
        let nsDatas = datas.map { $0 as NSData }
        let pointers = nsDatas.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = nsDatas.map { $0.length }
        let status: OSStatus = pointers.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { sp in
                f.codec == .hevc
                    ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: datas.count,
                                                                         parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                                                                         nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &desc)
                    : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: datas.count,
                                                                         parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                                                                         nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        withExtendedLifetime(nsDatas) {}
        try check(status, "create format description")
        return desc!
    }
}

public extension CMSampleBuffer {
    var isKeyframe: Bool {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false), CFArrayGetCount(arr) > 0 else { return true }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFDictionary.self)
        guard let v = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()) else { return true }
        return !CFBooleanGetValue(unsafeBitCast(v, to: CFBoolean.self))
    }
}
