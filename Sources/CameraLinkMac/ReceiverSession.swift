import Foundation
import CoreMedia
import CoreVideo
import CameraLinkTransport
import CameraLinkMedia

/// One connected phone, on the Mac. Runs entirely on the connection's queue and reports to the main
/// actor through `delegate` (throttled where it matters).
///
/// Timing model: phone timestamps are mapped into the Mac host clock with `ClockSyncEstimator`.
/// For recording we don't apply the raw estimate per frame (it moves by a few hundred µs on every refit,
/// which would jitter frame times). Instead a *slewed* offset follows the estimate at ≤ 0.5 ms per
/// second, NTP-style — smooth frame timing while still tracking crystal drift over long takes.
final class ReceiverSession: @unchecked Sendable {
    struct Stats: Equatable {
        var rttMs: Double = 0
        var fps: Double = 0
        var kbps: Int = 0
        var width = 0
        var height = 0
        var codec: VideoCodec = .hevc
        var droppedFrames = 0
        var driftPPM: Double = 0
        var latencyMs: Double = 0
    }

    let connection: FramedConnection
    var queue: DispatchQueue { connection.queue }

    /// Called on the session queue.
    var onHello: ((Hello) -> Void)?
    var onStatus: ((PhoneStatus) -> Void)?
    var onRemoteError: ((RemoteError) -> Void)?
    var onPrompterCommand: ((PrompterCommand) -> Void)?
    var onPrompterText: ((String) -> Void)?
    var onPrompterSeek: ((Double) -> Void)?
    var onClosed: ((String?) -> Void)?
    var onStats: ((Stats) -> Void)?
    /// Decoded frame (BGRA) with its Mac-clock PTS → preview, virtual camera, analysis.
    var onDecodedFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// Compressed sample on the Mac clock, format description attached → recorder.
    var onCompressedSample: ((CMSampleBuffer) -> Void)?
    /// Phone-mic audio on the Mac clock.
    var onPhoneAudio: ((CMSampleBuffer) -> Void)?

    private var clock = ClockSyncEstimator()
    private var slewedOffset: Int64?
    private var lastSlew = Date()
    private var depacketizer = VideoDepacketizer()
    private var decoder: VideoDecoder!
    private var audioFormat: AudioFormatPacket?
    private var pingSeq: UInt32 = 0
    private var pingTimer: DispatchSourceTimer?
    private var stats = Stats()
    private var frameTimes: [Date] = []
    private var byteWindow: [(Date, Int)] = []
    private var lastFramePTS: Int64 = 0

    init(connection: FramedConnection) {
        self.connection = connection
        decoder = VideoDecoder { [weak self] pb, pts in self?.onDecodedFrame?(pb, pts) }
    }

    func start() {
        connection.onMessage = { [weak self] in self?.handle($0) }
        connection.onState = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready: self.startPinging()
            case .closed(let reason):
                self.pingTimer?.cancel()
                self.decoder.invalidate()
                self.onClosed?(reason)
            case .connecting: break
            }
        }
        connection.start()
    }

    func close() { connection.close(reason: "closed by user") }

    func send(_ c: ControlMessage) { connection.send(control: c) }

    private func startPinging() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        // Burst of fast pings for a quick initial lock, then 1 Hz.
        var count = 0
        t.schedule(deadline: .now(), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            count += 1
            if count == 10 { t.schedule(deadline: .now() + 1, repeating: .seconds(1)) }
            self.pingSeq &+= 1
            self.connection.send(.ping(seq: self.pingSeq, t0: HostClock.nowNanos()))
            self.watchdog()
            self.publishStats()
        }
        t.resume()
        pingTimer = t
    }

    /// A TCP connection to a phone that vanished (Wi-Fi drop, cable pulled mid-frame) can stay "ready" for
    /// a long time; 3 s of silence is treated as a disconnect so reconnection starts promptly.
    private func watchdog() {
        if Date().timeIntervalSince(connection.lastReceive) > 3 {
            connection.close(reason: "no data for 3 s")
        }
    }

    /// Phone ns → Mac ns using the slewed offset (see type comment).
    func toMac(_ phone: Int64) -> Int64 {
        guard let off = slewedOffset else { return clock.toLocal(remote: phone) }
        return phone - off
    }

    var isClockSynced: Bool { slewedOffset != nil }

    private func updateSlew() {
        guard clock.isSynced else { return }
        let now = HostClock.nowNanos()
        let target = clock.offset(atLocal: now)
        guard let current = slewedOffset else { slewedOffset = target; return }
        let elapsed = Date().timeIntervalSince(lastSlew)
        lastSlew = Date()
        let maxStep = Int64(max(0.0005, elapsed * 0.0005) * 1e9)   // ≤ 0.5 ms per second
        let diff = target - current
        // Large jumps (> 50 ms, e.g. phone clock reset after reconnect) snap immediately.
        if abs(diff) > 50_000_000 { slewedOffset = target } else { slewedOffset = current + max(-maxStep, min(maxStep, diff)) }
    }

    private func handle(_ msg: WireMessage) {
        switch msg {
        case .pong(_, let t0, let t1):
            clock.add(t0: t0, t1: t1, t3: HostClock.nowNanos())
            updateSlew()
        case .control(let c):
            switch c {
            case .hello(let h): onHello?(h)
            case .status(let s): onStatus?(s)
            case .error(let e): onRemoteError?(e)
            case .prompterCommand(let cmd): onPrompterCommand?(cmd)
            case .prompterText(let t): onPrompterText?(t)
            case .prompterSeek(let p): onPrompterSeek?(p)
            default: break
            }
        case .videoFormat(let f):
            do {
                try depacketizer.apply(f)
                stats.width = Int(f.width); stats.height = Int(f.height); stats.codec = f.codec
            } catch { Log.media.error("bad format: \(String(describing: error))") }
        case .videoFrame(let f):
            guard f.stream == 0, depacketizer.formatDescription != nil else { return }
            frameTimes.append(Date())
            byteWindow.append((Date(), f.data.count))
            if lastFramePTS != 0, f.durationNanos > 0 {
                let gap = f.ptsNanos - lastFramePTS
                if gap > f.durationNanos * 3 / 2 { stats.droppedFrames += Int(gap / f.durationNanos) - 1 }
            }
            lastFramePTS = f.ptsNanos
            // Latency estimate: Mac now − frame capture time mapped into the Mac clock.
            if isClockSynced { stats.latencyMs = Double(HostClock.nowNanos() - toMac(f.ptsNanos)) / 1e6 }
            do {
                let sample = try depacketizer.sampleBuffer(f) { [unowned self] in self.toMac($0) }
                try? decoder.decode(sample)
                if isClockSynced { onCompressedSample?(sample) }
            } catch { Log.media.error("frame: \(String(describing: error))") }
        case .audioFormat(let a):
            audioFormat = a
        case .audioPCM(let p):
            guard let a = audioFormat, isClockSynced else { return }
            if let s = try? AudioUtils.sampleBuffer(pcm: p.samples, sampleRate: Double(a.sampleRate), channels: Int(a.channels),
                                                     pts: HostClock.time(toMac(p.ptsNanos))) {
                onPhoneAudio?(s)
            }
        case .ping(let seq, let t0):
            connection.send(.pong(seq: seq, t0: t0, t1: HostClock.nowNanos()))
        }
    }

    private func publishStats() {
        let now = Date()
        frameTimes.removeAll { now.timeIntervalSince($0) > 1 }
        byteWindow.removeAll { now.timeIntervalSince($0.0) > 2 }
        stats.fps = Double(frameTimes.count)
        stats.kbps = byteWindow.reduce(0) { $0 + $1.1 } * 8 / 2000
        stats.rttMs = Double(clock.lastRTT) / 1e6
        stats.driftPPM = clock.driftPPM
        onStats?(stats)
    }
}
