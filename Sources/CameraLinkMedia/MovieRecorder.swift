import Foundation
import AVFoundation
import CoreMedia

/// Writes one movie file: the phone's compressed video **passed through untouched** (no re-encode),
/// plus audio encoded to AAC (or kept as LPCM in .mov).
///
/// - Timeline: every sample must already be on one clock (the Mac host clock; phone video is mapped via
///   clock sync before it gets here). The session starts at the first video keyframe.
/// - Pause/resume: samples during pause are dropped, later samples are shifted back by the paused span;
///   resuming waits for a keyframe so the passthrough stream stays decodable.
/// - Crash safety: `movieFragmentInterval` writes a fragment every 2 s, so an interrupted file
///   (app crash, power loss) is still playable up to the last fragment.
///
/// Thread-confinement: call every method from one serial queue.
public final class MovieRecorder {
    public enum AudioCodec: String, CaseIterable, Codable, Sendable { case aac, pcm }

    public struct Config {
        public var url: URL
        public var videoFormat: CMFormatDescription
        public var audioFormat: CMFormatDescription?
        public var audioCodec: AudioCodec
        public var audioBitrate: Int
        public init(url: URL, videoFormat: CMFormatDescription, audioFormat: CMFormatDescription?, audioCodec: AudioCodec = .aac, audioBitrate: Int = 256_000) {
            self.url = url; self.videoFormat = videoFormat; self.audioFormat = audioFormat; self.audioCodec = audioCodec; self.audioBitrate = audioBitrate
        }
    }

    public enum State: Equatable { case waitingForKeyframe, recording, paused, finishing, finished, failed(String) }

    public let config: Config
    public private(set) var state: State = .waitingForKeyframe
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private var sessionStart: CMTime = .invalid
    private var pauseOffset: CMTime = .zero
    private var pausedAt: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var lastVideoDuration = CMTime(value: 1, timescale: 30)
    private var resumePending = false
    public private(set) var videoFrames = 0
    public private(set) var droppedVideoFrames = 0
    public private(set) var audioBuffers = 0

    public init(_ config: Config) throws {
        self.config = config
        writer = try AVAssetWriter(outputURL: config.url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: config.videoFormat)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw MediaError.invalid("writer rejected passthrough video input") }
        writer.add(videoInput)

        if let af = config.audioFormat, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(af)?.pointee {
            let channels = min(2, Int(asbd.mChannelsPerFrame))
            let settings: [String: Any]
            switch config.audioCodec {
            case .aac:
                settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: asbd.mSampleRate,
                            AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: config.audioBitrate]
            case .pcm:
                settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: asbd.mSampleRate,
                            AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
            }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: af)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw MediaError.invalid("writer rejected audio input") }
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }
        guard writer.startWriting() else {
            throw writer.error ?? MediaError.invalid("startWriting failed")
        }
    }

    public var duration: CMTime {
        guard sessionStart.isValid, lastVideoPTS.isValid else { return .zero }
        return lastVideoPTS - sessionStart - pauseOffset + lastVideoDuration
    }

    /// Returns true when a keyframe is needed from the sender (start or resume).
    public var needsKeyframe: Bool { state == .waitingForKeyframe || resumePending }

    public func appendVideo(_ sample: CMSampleBuffer) {
        guard writer.status == .writing else { fail(); return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let dur = CMSampleBufferGetDuration(sample)
        switch state {
        case .waitingForKeyframe:
            guard sample.isKeyframe else { return }
            writer.startSession(atSourceTime: pts)
            sessionStart = pts
            state = .recording
            Log.recorder.info("session started at \(pts.seconds)")
        case .paused:
            return
        case .recording:
            if resumePending {
                guard sample.isKeyframe else { return }
                // Close the gap: next frame lands one frame after the last written one.
                pauseOffset = pauseOffset + (pts - pausedAt)
                resumePending = false
                pausedAt = .invalid
            }
        default:
            return
        }
        // Monotonic guard: clock-sync corrections must never make PTS go backwards.
        if lastVideoPTS.isValid, pts <= lastVideoPTS {
            droppedVideoFrames += 1
            return
        }
        guard videoInput.isReadyForMoreMediaData else { droppedVideoFrames += 1; return }
        let out = pauseOffset == .zero ? sample : retimed(sample, offset: pauseOffset)
        if videoInput.append(out) {
            videoFrames += 1
            lastVideoPTS = pts
            if dur.isValid, dur > .zero { lastVideoDuration = dur }
        } else {
            fail()
        }
    }

    public func appendAudio(_ sample: CMSampleBuffer) {
        guard let audioInput, state == .recording, !resumePending, writer.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts >= sessionStart else { return }   // before the first video frame
        guard audioInput.isReadyForMoreMediaData else { return }
        let out = pauseOffset == .zero ? sample : retimed(sample, offset: pauseOffset)
        if audioInput.append(out) { audioBuffers += 1 } else { fail() }
    }

    public func pause() {
        guard state == .recording else { return }
        state = .paused
        pausedAt = lastVideoPTS.isValid ? lastVideoPTS + lastVideoDuration : .invalid
    }

    /// After calling, the sender should be asked for a keyframe (`needsKeyframe` becomes true).
    public func resume() {
        guard state == .paused else { return }
        state = .recording
        resumePending = pausedAt.isValid
    }

    public func finish() async throws -> URL {
        guard writer.status == .writing else {
            throw writer.error ?? MediaError.invalid("writer not writing (status \(writer.status.rawValue))")
        }
        state = .finishing
        if sessionStart.isValid == false {
            writer.cancelWriting()
            state = .finished
            throw MediaError.invalid("no video was recorded")
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        if lastVideoPTS.isValid { writer.endSession(atSourceTime: lastVideoPTS - pauseOffset + lastVideoDuration) }
        await writer.finishWriting()
        if writer.status == .completed {
            state = .finished
            Log.recorder.info("finished \(self.config.url.lastPathComponent): \(self.videoFrames) frames, \(self.audioBuffers) audio buffers, dropped \(self.droppedVideoFrames)")
            return config.url
        }
        let err = writer.error ?? MediaError.invalid("finishWriting status \(writer.status.rawValue)")
        state = .failed(String(describing: err))
        throw err
    }

    private func fail() {
        if case .failed = state { return }
        let msg = writer.error.map { String(describing: $0) } ?? "writer status \(writer.status.rawValue)"
        Log.recorder.error("recorder failed: \(msg)")
        state = .failed(msg)
    }

    private func retimed(_ sample: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timings = [CMSampleTimingInfo](repeating: .init(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
        for i in timings.indices {
            timings[i].presentationTimeStamp = timings[i].presentationTimeStamp - offset
            if timings[i].decodeTimeStamp.isValid { timings[i].decodeTimeStamp = timings[i].decodeTimeStamp - offset }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timings, sampleBufferOut: &out)
        return out ?? sample
    }
}

public enum MovieExport {
    /// Lossless remux of a finished .mov into .mp4 (passthrough: no re-encode).
    public static func remuxToMP4(_ src: URL, to dst: URL) async throws {
        let asset = AVURLAsset(url: src)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaError.invalid("passthrough export unavailable")
        }
        try? FileManager.default.removeItem(at: dst)
        try await session.export(to: dst, as: .mp4)
    }

    /// Lossless trim (keyframe-accurate start) — used by the post-recording trim tool.
    public static func trim(_ src: URL, to dst: URL, range: CMTimeRange, fileType: AVFileType) async throws {
        let asset = AVURLAsset(url: src)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw MediaError.invalid("passthrough export unavailable")
        }
        session.timeRange = range
        try? FileManager.default.removeItem(at: dst)
        try await session.export(to: dst, as: fileType)
    }
}
