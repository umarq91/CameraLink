import Foundation
import CoreMedia
import CameraLinkMedia

/// Phone-side protocol endpoint shared by the iOS app and the test sender: greets the Mac, answers
/// clock-sync pings immediately, forwards control messages, and sends encoded video with backpressure.
///
/// Backpressure policy (why): TCP never loses data, so a link slower than the encoder makes latency grow
/// without bound. When more than ~1.5 s of video is queued we drop frames up to the next keyframe and
/// ask the encoder for one. The Mac counts the gap; the optional on-phone backup keeps every frame.
public final class SenderLink: @unchecked Sendable {
    public var onControl: ((ControlMessage) -> Void)?
    public var onConnectionChange: ((FramedConnection?) -> Void)?
    public var onNeedKeyframe: (() -> Void)?
    public var helloProvider: () -> Hello

    public private(set) var connection: FramedConnection?
    public private(set) var sentFrames = 0
    public private(set) var droppedFrames = 0
    public var targetBitrateKbps = 20_000

    private let lock = NSLock()
    private var packetizer = VideoPacketizer()
    private var dropping = false
    private var bytesWindow: [(Date, Int)] = []

    public init(helloProvider: @escaping () -> Hello) { self.helloProvider = helloProvider }

    public func attach(_ conn: FramedConnection) {
        lock.lock()
        connection = conn
        packetizer.reset()     // new peer needs the format packet again
        dropping = false
        lock.unlock()
        conn.onState = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                conn.send(control: .hello(self.helloProvider()))
                self.onNeedKeyframe?()
                self.onConnectionChange?(conn)
            case .closed:
                self.lock.lock()
                if self.connection === conn { self.connection = nil }
                self.lock.unlock()
                self.onConnectionChange?(nil)
            case .connecting: break
            }
        }
        conn.onMessage = { [weak self, weak conn] msg in
            guard let self else { return }
            switch msg {
            case .ping(let seq, let t0):
                conn?.send(.pong(seq: seq, t0: t0, t1: HostClock.nowNanos()))
            case .control(let c):
                if case .requestKeyframe = c { self.onNeedKeyframe?() }
                self.onControl?(c)
            default: break
            }
        }
    }

    public var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return connection?.state == .ready }

    /// Call from the encoder output. Thread-safe.
    public func sendVideo(_ sample: CMSampleBuffer) {
        lock.lock()
        guard let conn = connection, conn.state == .ready else { lock.unlock(); return }
        let maxBacklog = max(2_000_000, targetBitrateKbps * 1000 / 8 * 3 / 2)
        let key = sample.isKeyframe
        if conn.pendingBytes > maxBacklog { dropping = true }
        if dropping {
            if key && conn.pendingBytes < maxBacklog / 2 { dropping = false } else {
                droppedFrames += 1
                lock.unlock()
                if key || droppedFrames % 30 == 1 { onNeedKeyframe?() }
                return
            }
        }
        let packets: (format: VideoFormatPacket?, frame: VideoFramePacket)
        do { packets = try packetizer.packets(from: sample) } catch {
            lock.unlock(); Log.transport.error("packetize: \(String(describing: error))"); return
        }
        sentFrames += 1
        bytesWindow.append((Date(), packets.frame.data.count))
        lock.unlock()
        if let f = packets.format { conn.send(.videoFormat(f)) }
        conn.send(.videoFrame(packets.frame))
    }

    public func sendAudioFormat(_ f: AudioFormatPacket) { connection?.send(.audioFormat(f)) }
    public func sendAudio(_ p: AudioPCMPacket) { connection?.send(.audioPCM(p)) }
    public func sendStatus(_ s: PhoneStatus) { connection?.send(control: .status(s)) }

    /// Actual video bitrate over the last 2 s.
    public var measuredKbps: Int {
        lock.lock(); defer { lock.unlock() }
        let cutoff = Date().addingTimeInterval(-2)
        bytesWindow.removeAll { $0.0 < cutoff }
        return bytesWindow.reduce(0) { $0 + $1.1 } * 8 / 2000
    }
}
