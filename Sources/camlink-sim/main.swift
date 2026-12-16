import Foundation
import CoreMedia
import CameraLinkTransport
import CameraLinkMedia

// camlink-sim — a protocol-exact stand-in for the iPhone app, for testing the Mac app without a phone.
// It runs the same CameraServer/SenderLink/VideoEncoder code as the iOS app and obeys the Mac's
// config (canvas, fps, codec, bitrate), streaming an orientation test card instead of camera frames.
//
//   swift run camlink-sim [--name NAME] [--pair 'camlink://pair?...'] [--audio] [--usb-port N] [--wifi-port N]
//
// The Mac app connects via "Direct (127.0.0.1)" for the USB-equivalent plain path, or via Bonjour
// (TLS-PSK) after passing the pairing link shown in the Mac app's Pair sheet.

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let name = opt("--name") ?? "CameraLink Simulator"
let usbPort = UInt16(opt("--usb-port") ?? "") ?? Wire.usbPort
let wifiPort = UInt16(opt("--wifi-port") ?? "") ?? Wire.wifiPort
let sendAudio = args.contains("--audio")
var pairings: [PairingRecord] = []
if let p = opt("--pair") {
    guard let url = URL(string: p), let rec = PairingRecord(url: url) else { print("invalid --pair URL"); exit(2) }
    pairings.append(rec)
    print("paired with \(rec.macName)")
}

final class Simulator: @unchecked Sendable {
    let queue = DispatchQueue(label: "sim.capture")
    let server: CameraServer
    let link: SenderLink
    var config = StreamConfig(cameraID: "sim-back-wide")
    var encoder: VideoEncoder?
    var pattern: TestPattern?
    var timer: DispatchSourceTimer?
    var frameIndex = 0
    var outSize = IntSize(width: 1080, height: 1920)
    var audioPhase = 0.0
    var fpsCounter: [Date] = []
    var zoom = 1.0

    static let cameras = [
        CameraInfo(id: "sim-back-wide", name: "Simulated Back Wide", position: .back, lens: .wide,
                   formats: [.init(width: 1920, height: 1080, maxFPS: 60, hdr: false), .init(width: 3840, height: 2160, maxFPS: 30, hdr: false)],
                   minZoom: 1, maxZoom: 6, hasTorch: true, manualFocus: true, manualExposure: true,
                   minISO: 32, maxISO: 3200, minShutter: 1.0 / 8000, maxShutter: 1.0 / 3),
        CameraInfo(id: "sim-front", name: "Simulated Front", position: .front, lens: .trueDepth,
                   formats: [.init(width: 1920, height: 1080, maxFPS: 60, hdr: false)],
                   minZoom: 1, maxZoom: 3, hasTorch: false, manualFocus: false, manualExposure: true,
                   minISO: 32, maxISO: 2000, minShutter: 1.0 / 8000, maxShutter: 1.0 / 3),
    ]

    init(name: String, pairings: [PairingRecord], usbPort: UInt16, wifiPort: UInt16) {
        server = CameraServer(serviceName: name, pairings: pairings, usbPort: usbPort, wifiPort: wifiPort)
        link = SenderLink {
            Hello(deviceName: name, model: "Simulator", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString, cameras: Simulator.cameras)
        }
    }

    func start() throws {
        link.onNeedKeyframe = { [weak self] in self?.encoder?.requestKeyframe() }
        link.onControl = { [weak self] c in self?.queue.async { self?.handle(c) } }
        link.onConnectionChange = { conn in
            print(conn.map { "connected (\($0.kind.rawValue))" } ?? "disconnected")
        }
        server.onConnection = { [weak self] conn in self?.link.attach(conn) }
        server.onListenerError = { print("listener error: \($0)") }
        try server.start()
        queue.async { self.reconfigure() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sendStatus() }
        print("listening: USB-equivalent 127.0.0.1:\(usbPort) (plain), Wi-Fi :\(wifiPort) (TLS-PSK, Bonjour \"\(name)\")")
    }

    func handle(_ c: ControlMessage) {
        switch c {
        case .config(let cfg):
            print("config: \(cfg.canvas.label) @\(cfg.fps)fps \(cfg.codec.rawValue) \(cfg.bitrateKbps)kbps capture \(cfg.captureHeight)p")
            config = cfg
            reconfigure()
        case .control(let k):
            if let z = k.zoom { zoom = z }
            print("camera control: \(k)")
        default: break
        }
    }

    func reconfigure() {
        encoder?.invalidate()
        let sensor = config.captureHeight >= 2160 ? IntSize(width: 3840, height: 2160) : IntSize(width: 1920, height: 1080)
        let rotated = CanvasGeometry.rotatedSize(sensor: sensor, rotation: config.canvas.rotation)
        outSize = CanvasGeometry.outputSize(source: rotated, canvas: config.canvas)
        pattern = TestPattern(width: outSize.width, height: outSize.height)
        link.targetBitrateKbps = config.bitrateKbps
        do {
            encoder = try VideoEncoder(settings: .init(codec: config.codec, width: outSize.width, height: outSize.height,
                                                       fps: config.fps, bitrateKbps: config.bitrateKbps)) { [link] s in link.sendVideo(s) }
        } catch {
            print("encoder error: \(error)"); return
        }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(config.fps), leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        if config.phoneAudio || sendAudio { link.sendAudioFormat(.init(sampleRate: 48000, channels: 1)) }
    }

    func tick() {
        guard link.isConnected, let pattern, let encoder else { return }
        let now = HostClock.nowNanos()
        guard let pb = pattern.frame(index: frameIndex, label: "\(name) · zoom \(String(format: "%.1f", zoom))×", hostTimeNanos: now) else { return }
        encoder.encode(pb, pts: HostClock.time(now), duration: CMTime(value: 1, timescale: CMTimeScale(config.fps)))
        frameIndex += 1
        fpsCounter.append(Date())
        if config.phoneAudio || sendAudio { emitAudio(now: now) }
    }

    /// 1 kHz tone beeping once per second, aligned to frame%fps==0 → makes A/V offset measurable.
    func emitAudio(now: Int64) {
        let samples = 48000 / config.fps
        var pcm = Data(count: samples * 2)
        let beep = frameIndex % config.fps < 3
        pcm.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<samples {
                audioPhase += 2 * .pi * 1000 / 48000
                p[i] = beep ? Int16(sin(audioPhase) * 12000).littleEndian : 0
            }
        }
        link.sendAudio(.init(ptsNanos: now, samples: pcm))
    }

    func sendStatus() {
        let cutoff = Date().addingTimeInterval(-1)
        queue.async { [self] in
            fpsCounter.removeAll { $0 < cutoff }
            link.sendStatus(PhoneStatus(battery: 0.8, charging: true, thermal: .nominal, fps: Double(fpsCounter.count),
                                        bitrateKbps: link.measuredKbps, width: outSize.width, height: outSize.height,
                                        cameraID: config.cameraID, backupRecording: false, iso: 100, shutter: 1.0 / 60,
                                        lensPosition: 0.5, temperature: 5200, zoom: zoom))
        }
    }
}

let sim = Simulator(name: name, pairings: pairings, usbPort: usbPort, wifiPort: wifiPort)
do { try sim.start() } catch { print("failed to start: \(error)"); exit(1) }
signal(SIGINT) { _ in print("bye"); exit(0) }
RunLoop.main.run()
