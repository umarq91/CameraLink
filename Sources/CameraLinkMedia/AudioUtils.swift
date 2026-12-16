import Foundation
import AVFoundation
import CoreMedia
import Accelerate

public struct AudioLevel: Equatable, Sendable {
    public var rmsDB: Float
    public var peakDB: Float
    public static let silent = AudioLevel(rmsDB: -120, peakDB: -120)
    public init(rmsDB: Float, peakDB: Float) { self.rmsDB = rmsDB; self.peakDB = peakDB }
}

public enum AudioUtils {
    /// RMS/peak in dBFS for an LPCM sample buffer (Int16 or Float32, interleaved or not).
    public static func level(of sample: CMSampleBuffer) -> AudioLevel {
        guard let desc = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return .silent }
        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: &listSize, bufferListOut: nil,
                                                                bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: abl,
                                                                      bufferListSize: listSize, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &block) == noErr else { return .silent }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        var sumSquares: Float = 0, peak: Float = 0, count = 0
        for buf in UnsafeMutableAudioBufferListPointer(abl) {
            guard let data = buf.mData else { continue }
            if isFloat && asbd.mBitsPerChannel == 32 {
                let n = Int(buf.mDataByteSize) / 4
                let p = data.assumingMemoryBound(to: Float.self)
                var ss: Float = 0, mx: Float = 0
                vDSP_svesq(p, 1, &ss, vDSP_Length(n)); vDSP_maxmgv(p, 1, &mx, vDSP_Length(n))
                sumSquares += ss; peak = max(peak, mx); count += n
            } else if !isFloat && asbd.mBitsPerChannel == 16 {
                let n = Int(buf.mDataByteSize) / 2
                let p = data.assumingMemoryBound(to: Int16.self)
                var f = [Float](repeating: 0, count: n)
                vDSP_vflt16(p, 1, &f, 1, vDSP_Length(n))
                var scale: Float = 1.0 / 32768
                vDSP_vsmul(f, 1, &scale, &f, 1, vDSP_Length(n))
                var ss: Float = 0, mx: Float = 0
                vDSP_svesq(f, 1, &ss, vDSP_Length(n)); vDSP_maxmgv(f, 1, &mx, vDSP_Length(n))
                sumSquares += ss; peak = max(peak, mx); count += n
            }
        }
        guard count > 0 else { return .silent }
        let rms = sqrt(sumSquares / Float(count))
        return AudioLevel(rmsDB: 20 * log10(max(rms, 1e-6)), peakDB: 20 * log10(max(peak, 1e-6)))
    }

    /// Interleaved s16le PCM from the phone → CMSampleBuffer stamped on the local clock.
    public static func sampleBuffer(pcm: Data, sampleRate: Double, channels: Int, pts: CMTime) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1,
                                               mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 16, mReserved: 0)
        var desc: CMAudioFormatDescription?
        try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                 magicCookie: nil, extensions: nil, formatDescriptionOut: &desc), "CMAudioFormatDescriptionCreate")
        let frames = pcm.count / (2 * channels)
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: pcm.count, blockAllocator: nil,
                                                     customBlockSource: nil, offsetToData: 0, dataLength: pcm.count,
                                                     flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block), "CMBlockBufferCreate")
        try pcm.withUnsafeBytes { try check(CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: pcm.count), "copy pcm") }
        var sample: CMSampleBuffer?
        try check(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: desc!,
                                                                       sampleCount: frames, presentationTimeStamp: pts,
                                                                       packetDescriptions: nil, sampleBufferOut: &sample), "CMAudioSampleBufferCreate")
        return sample!
    }

    /// Converts an LPCM capture buffer to interleaved s16le bytes (phone → wire).
    public static func interleavedInt16(from sample: CMSampleBuffer) -> (data: Data, sampleRate: Double, channels: Int)? {
        guard let desc = CMSampleBufferGetFormatDescription(sample),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return nil }
        guard let fmt = AVAudioFormat(streamDescription: [asbd]) else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList) == noErr else { return nil }
        let channels = min(2, Int(asbd.mChannelsPerFrame))
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: asbd.mSampleRate, channels: AVAudioChannelCount(channels), interleaved: true),
              let conv = AVAudioConverter(from: fmt, to: outFmt),
              let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: pcm.frameLength) else { return nil }
        do { try conv.convert(to: out, from: pcm) } catch { return nil }
        let bytes = Int(out.frameLength) * channels * 2
        return (Data(bytes: out.int16ChannelData![0], count: bytes), asbd.mSampleRate, channels)
    }
}
