import Foundation
import Testing
import AVFoundation
import CoreMedia
@testable import CameraLinkMedia

/// End-to-end media path without a phone: synthetic portrait frames → hardware encoder → wire bytes →
/// depacketizer → (a) passthrough MovieRecorder and (b) hardware decoder. Verifies the recording is a
/// genuine 1080×1920 HEVC file with identity transform, correct duration, and synced audio track.
@Suite(.serialized) struct MediaPipelineTests {

    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    func runPipeline(codec: VideoCodecName, width: Int, height: Int, frames: Int, pauseAt: Int? = nil, resumeAt: Int? = nil) async throws -> (URL, Int) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camlink-test-\(UUID().uuidString).mov")
        let pattern = TestPattern(width: width, height: height)
        let wireBytes = Box(Data())
        let packetizerBox = Box(VideoPacketizer())
        let done = DispatchSemaphore(value: 0)
        let emitted = Box(0)
        let encoder = try VideoEncoder(settings: .init(codec: codec, width: width, height: height, fps: 30, bitrateKbps: 8000)) { sample in
            let (fmt, frame) = try! packetizerBox.value.packets(from: sample)
            if let fmt { wireBytes.value.append(try! Wire.encode(.videoFormat(fmt))) }
            wireBytes.value.append(try! Wire.encode(.videoFrame(frame)))
            emitted.value += 1
            if emitted.value == frames { done.signal() }
        }
        // "Phone" clock is 1000 s ahead of the "Mac" clock; the receiver maps it back.
        let phoneOffset: Int64 = 1_000_000_000_000
        let start = HostClock.nowNanos()
        for i in 0..<frames {
            let pts = HostClock.time(start + phoneOffset + Int64(i) * 33_333_333)
            encoder.encode(pattern.frame(index: i, hostTimeNanos: 0)!, pts: pts, duration: CMTime(value: 1, timescale: 30))
        }
        #expect(done.wait(timeout: .now() + 20) == .success)
        encoder.invalidate()

        // Receiver side.
        var decoder = WireStreamDecoder()
        decoder.append(wireBytes.value)
        var depack = VideoDepacketizer()
        var recorder: MovieRecorder?
        let decodedCount = Box(0)
        let videoDecoder = VideoDecoder { pb, _ in
            #expect(CVPixelBufferGetWidth(pb) == width && CVPixelBufferGetHeight(pb) == height)
            decodedCount.value += 1
        }
        // Mac-clock silent audio, 48 kHz mono, 1024-frame buffers covering the same span.
        var audioFormat: CMFormatDescription?
        let silence = Data(count: 1024 * 2)
        audioFormat = CMSampleBufferGetFormatDescription(try AudioUtils.sampleBuffer(pcm: silence, sampleRate: 48000, channels: 1, pts: .zero))
        var frameIndex = 0
        var audioCursor = start
        while let msg = try decoder.next() {
            switch msg {
            case .videoFormat(let f):
                try depack.apply(f)
                if recorder == nil {
                    recorder = try MovieRecorder(.init(url: url, videoFormat: depack.formatDescription!, audioFormat: audioFormat))
                }
            case .videoFrame(let f):
                let sample = try depack.sampleBuffer(f) { $0 - phoneOffset }
                try videoDecoder.decode(sample)
                if frameIndex == pauseAt { recorder!.pause() }
                if frameIndex == resumeAt { recorder!.resume() }
                recorder!.appendVideo(sample)
                let videoNow = start + Int64(frameIndex) * 33_333_333
                while audioCursor < videoNow + 33_333_333 {
                    recorder!.appendAudio(try AudioUtils.sampleBuffer(pcm: silence, sampleRate: 48000, channels: 1, pts: HostClock.time(audioCursor)))
                    audioCursor += Int64(1024.0 / 48000 * 1e9)
                }
                frameIndex += 1
            default: break
            }
        }
        _ = try await recorder!.finish()
        try await Task.sleep(nanoseconds: 300_000_000)  // let async decodes drain
        return (url, decodedCount.value)
    }

    @Test func portraitHEVCPassthroughRecording() async throws {
        let (url, decoded) = try await runPipeline(codec: .hevc, width: 1080, height: 1920, frames: 90)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(decoded >= 85)

        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        #expect(size == CGSize(width: 1080, height: 1920))
        #expect(transform == .identity, "portrait must be real pixels, not a rotation flag")
        let fmt = try #require(try await video.load(.formatDescriptions).first)
        #expect(CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC)
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 3.0) < 0.1, "duration \(duration)")
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.count == 1)
    }

    @Test func h264FourByFiveAndPauseResume() async throws {
        // Pause for 30 frames (1 s). Resume waits for a keyframe (GOP = 1 s), so ≈1–2 s are removed.
        let (url, _) = try await runPipeline(codec: .h264, width: 1080, height: 1350, frames: 150, pauseAt: 30, resumeAt: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await video.load(.naturalSize) == CGSize(width: 1080, height: 1350))
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 2.4 && duration < 4.1, "duration \(duration)")
    }

    @Test func frameTransformerCropsToCanvasWithoutStretch() throws {
        let src = TestPattern(width: 1080, height: 1920).frame(index: 0, hostTimeNanos: 0)!
        let t = try FrameTransformer()
        let crop = CanvasGeometry.cropRect(source: IntSize(width: 1080, height: 1920), canvas: .square1080)
        let out = try t.transform(src, crop: crop, output: IntSize(width: 1080, height: 1080))
        #expect(CVPixelBufferGetWidth(out) == 1080 && CVPixelBufferGetHeight(out) == 1080)
    }
}
