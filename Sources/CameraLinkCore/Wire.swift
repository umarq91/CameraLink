import Foundation

/// Message types on the wire. See docs/PROTOCOL.md.
public enum WireType: UInt8, Sendable {
    case control = 0x01
    case videoFormat = 0x10
    case videoFrame = 0x11
    case audioFormat = 0x20
    case audioPCM = 0x21
    case ping = 0x30
    case pong = 0x31
}

public enum WireError: Error, Equatable {
    case frameTooLarge(Int)
    case truncated
    case unknownType(UInt8)
    case invalid(String)
}

public enum VideoCodec: UInt8, Codable, Sendable {
    case h264 = 1
    case hevc = 2
}

public struct VideoFormatPacket: Equatable, Sendable {
    public var stream: UInt8
    public var codec: VideoCodec
    public var width: UInt32
    public var height: UInt32
    public var parameterSets: [Data]
    public init(stream: UInt8, codec: VideoCodec, width: UInt32, height: UInt32, parameterSets: [Data]) {
        self.stream = stream; self.codec = codec; self.width = width; self.height = height; self.parameterSets = parameterSets
    }
}

public struct VideoFramePacket: Equatable, Sendable {
    public var stream: UInt8
    public var isKeyframe: Bool
    public var ptsNanos: Int64
    public var durationNanos: Int64
    /// AVCC: 4-byte big-endian length-prefixed NAL units.
    public var data: Data
    public init(stream: UInt8, isKeyframe: Bool, ptsNanos: Int64, durationNanos: Int64, data: Data) {
        self.stream = stream; self.isKeyframe = isKeyframe; self.ptsNanos = ptsNanos; self.durationNanos = durationNanos; self.data = data
    }
}

public struct AudioFormatPacket: Equatable, Sendable {
    public var sampleRate: UInt32
    public var channels: UInt8
    public var bitsPerSample: UInt8
    public init(sampleRate: UInt32, channels: UInt8, bitsPerSample: UInt8 = 16) {
        self.sampleRate = sampleRate; self.channels = channels; self.bitsPerSample = bitsPerSample
    }
}

public struct AudioPCMPacket: Equatable, Sendable {
    public var ptsNanos: Int64
    /// Interleaved signed 16-bit little-endian samples.
    public var samples: Data
    public init(ptsNanos: Int64, samples: Data) { self.ptsNanos = ptsNanos; self.samples = samples }
}

public enum WireMessage: Equatable, Sendable {
    case control(ControlMessage)
    case videoFormat(VideoFormatPacket)
    case videoFrame(VideoFramePacket)
    case audioFormat(AudioFormatPacket)
    case audioPCM(AudioPCMPacket)
    case ping(seq: UInt32, t0: Int64)
    case pong(seq: UInt32, t0: Int64, t1: Int64)
}

public enum Wire {
    public static let maxFrameLength = 16 * 1024 * 1024
    public static let usbPort: UInt16 = 47810
    public static let wifiPort: UInt16 = 47811
    public static let bonjourType = "_camlink._tcp"
    public static let protocolVersion = 1

    private static let jsonEncoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e
    }()

    /// Serializes a message including its 4-byte length prefix.
    public static func encode(_ message: WireMessage) throws -> Data {
        var body = ByteWriter()
        switch message {
        case .control(let c):
            body.u8(WireType.control.rawValue)
            body.bytes(try jsonEncoder.encode(c))
        case .videoFormat(let f):
            body.u8(WireType.videoFormat.rawValue)
            body.u8(f.stream); body.u8(f.codec.rawValue); body.u32(f.width); body.u32(f.height)
            guard f.parameterSets.count <= 255 else { throw WireError.invalid("too many parameter sets") }
            body.u8(UInt8(f.parameterSets.count))
            for ps in f.parameterSets {
                guard ps.count <= UInt16.max else { throw WireError.invalid("parameter set too large") }
                body.u16(UInt16(ps.count)); body.bytes(ps)
            }
        case .videoFrame(let v):
            body.u8(WireType.videoFrame.rawValue)
            body.u8(v.stream); body.u8(v.isKeyframe ? 1 : 0); body.i64(v.ptsNanos); body.i64(v.durationNanos)
            body.bytes(v.data)
        case .audioFormat(let a):
            body.u8(WireType.audioFormat.rawValue)
            body.u32(a.sampleRate); body.u8(a.channels); body.u8(a.bitsPerSample)
        case .audioPCM(let a):
            body.u8(WireType.audioPCM.rawValue)
            body.i64(a.ptsNanos); body.bytes(a.samples)
        case .ping(let seq, let t0):
            body.u8(WireType.ping.rawValue); body.u32(seq); body.i64(t0)
        case .pong(let seq, let t0, let t1):
            body.u8(WireType.pong.rawValue); body.u32(seq); body.i64(t0); body.i64(t1)
        }
        guard body.data.count <= maxFrameLength else { throw WireError.frameTooLarge(body.data.count) }
        var out = ByteWriter()
        out.u32(UInt32(body.data.count))
        out.bytes(body.data)
        return out.data
    }

    /// Decodes one message body (type byte + payload, without the length prefix).
    public static func decodeBody(_ body: Data) throws -> WireMessage {
        var r = ByteReader(body)
        let rawType = try r.u8()
        guard let type = WireType(rawValue: rawType) else { throw WireError.unknownType(rawType) }
        switch type {
        case .control:
            return .control(try JSONDecoder().decode(ControlMessage.self, from: r.rest()))
        case .videoFormat:
            let stream = try r.u8()
            guard let codec = VideoCodec(rawValue: try r.u8()) else { throw WireError.invalid("codec") }
            let w = try r.u32(), h = try r.u32()
            let n = Int(try r.u8())
            var sets: [Data] = []
            for _ in 0..<n { sets.append(try r.bytes(Int(try r.u16()))) }
            return .videoFormat(.init(stream: stream, codec: codec, width: w, height: h, parameterSets: sets))
        case .videoFrame:
            let stream = try r.u8(), flags = try r.u8()
            let pts = try r.i64(), dur = try r.i64()
            return .videoFrame(.init(stream: stream, isKeyframe: flags & 1 != 0, ptsNanos: pts, durationNanos: dur, data: r.rest()))
        case .audioFormat:
            return .audioFormat(.init(sampleRate: try r.u32(), channels: try r.u8(), bitsPerSample: try r.u8()))
        case .audioPCM:
            let pts = try r.i64()
            return .audioPCM(.init(ptsNanos: pts, samples: r.rest()))
        case .ping:
            return .ping(seq: try r.u32(), t0: try r.i64())
        case .pong:
            return .pong(seq: try r.u32(), t0: try r.i64(), t1: try r.i64())
        }
    }
}

/// Incremental decoder for a byte stream: feed arbitrary chunks, get whole messages out.
public struct WireStreamDecoder {
    private var buffer = Data()
    public init() {}

    public mutating func append(_ chunk: Data) { buffer.append(chunk) }

    /// Returns the next complete message, or nil when more bytes are needed.
    /// Unknown message types are skipped (forward compatibility).
    public mutating func next() throws -> WireMessage? {
        while true {
            guard buffer.count >= 4 else { return nil }
            let start = buffer.startIndex
            let len = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard len > 0, len <= Wire.maxFrameLength else { throw WireError.frameTooLarge(len) }
            guard buffer.count >= 4 + len else { return nil }
            let body = buffer.subdata(in: (start + 4)..<(start + 4 + len))
            buffer.removeSubrange(start..<(start + 4 + len))
            do {
                return try Wire.decodeBody(body)
            } catch WireError.unknownType {
                continue
            }
        }
    }
}

// MARK: - Byte helpers

struct ByteWriter {
    var data = Data()
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func i64(_ v: Int64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
    mutating func bytes(_ d: Data) { data.append(d) }
}

struct ByteReader {
    let data: Data
    var offset: Int
    init(_ data: Data) { self.data = data; self.offset = data.startIndex }

    mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, offset + n <= data.endIndex else { throw WireError.truncated }
        defer { offset += n }
        return data.subdata(in: offset..<(offset + n))
    }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u16() throws -> UInt16 { try take(2).reduce(0) { $0 << 8 | UInt16($1) } }
    mutating func u32() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func i64() throws -> Int64 { Int64(bitPattern: try take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
    mutating func bytes(_ n: Int) throws -> Data { try take(n) }
    mutating func rest() -> Data { defer { offset = data.endIndex }; return data.subdata(in: offset..<data.endIndex) }
}
