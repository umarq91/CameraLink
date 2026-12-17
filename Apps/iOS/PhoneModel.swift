import Foundation
import AVFoundation
import UIKit
import Observation
import CameraLinkTransport
import CameraLinkMedia

/// iPhone app state + pipeline: capture → (crop/scale if needed) → hardware encoder → SenderLink (to Mac)
/// and optional on-phone backup recording of the very same encoded samples.
@MainActor @Observable
final class PhoneModel {
    enum LinkState: Equatable { case waiting, connected(LinkKind, String?) }

    private(set) var link: LinkState = .waiting
    private(set) var outputSize = IntSize(width: 1080, height: 1920)
    private(set) var fps: Double = 0
    private(set) var kbps = 0
    private(set) var interruption: String?
    private(set) var lastError: String?
    private(set) var backupRecording = false
    /// The Mac is recording a take (the phone keeps its orientation until it stops).
    private(set) var macRecording = false
    /// Rotation in use (90 = upright). Drives the on-screen size chip and tells the Mac how the phone is held.
    private(set) var rotation = 90
    /// Set when the phone is held the wrong way for the canvas (most of the picture would be cropped away).
    private(set) var orientationHint: String?
    private(set) var thermal: ThermalLevel = .nominal
    private(set) var battery: Double = 1
    private(set) var charging = false
    /// Teleprompter from the Mac; nil unless the user turned on "Show on iPhone" there.
    private(set) var prompter: PrompterState?
    private(set) var prompterAnchor = Date()
    /// The Mac has a script ready (its text arrives only once it's shown on the phone).
    private(set) var scriptAvailable = false
    /// Script written on this phone. Kept locally and sent to the Mac (now, or when it next connects).
    private(set) var scriptDraft = UserDefaults.standard.string(forKey: "phone.scriptDraft") ?? ""
    private var draftUnsynced = UserDefaults.standard.bool(forKey: "phone.scriptUnsynced") {
        didSet { UserDefaults.standard.set(draftUnsynced, forKey: "phone.scriptUnsynced") }
    }
    var showScriptEditor = false
    /// Teleprompter area height as a fraction of the screen (phone-only setting).
    var prompterHeight: Double = UserDefaults.standard.object(forKey: "phone.prompterHeight") as? Double ?? 0.36 {
        didSet { UserDefaults.standard.set(prompterHeight, forKey: "phone.prompterHeight") }
    }
    static let prompterHeightRange: ClosedRange<Double> = 0.2...0.88
    var isConnected: Bool { if case .connected = link { true } else { false } }
    private(set) var pairings: [PairingRecord] = PairingStore.all()
    private(set) var cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    var showControls = true
    var screenDimmed = false
    var scanning = false { didSet { capture.setQRScanning(scanning) } }
    var pairMessage: String?

    let capture = CaptureController()
    @ObservationIgnored private let server: CameraServer
    @ObservationIgnored private let sender: SenderLink
    @ObservationIgnored private let pipeline: Pipeline
    @ObservationIgnored private var statusTimer: Timer?
    @ObservationIgnored private var config = StreamConfig()
    @ObservationIgnored private var macName: String?

    init() {
        let name = UIDevice.current.name
        server = CameraServer(serviceName: name, pairings: PairingStore.all())
        let capture = self.capture
        sender = SenderLink {
            Hello(deviceName: name, model: Self.modelIdentifier, systemVersion: UIDevice.current.systemVersion, cameras: capture.cameras)
        }
        pipeline = Pipeline(sender: sender)
    }

    static var modelIdentifier: String {
        var s = utsname(); uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        AVCaptureDevice.requestAccess(for: .video) { ok in
            Task { @MainActor in
                self.cameraAuthorized = ok
                guard ok else { return }
                self.startPipeline()
            }
        }
    }

    private func startPipeline() {
        capture.videoHandler = { [pipeline] s in pipeline.handleVideo(s) }
        capture.audioHandler = { [pipeline, capture] s in pipeline.handleAudio(s, clock: capture.session.synchronizationClock) }
        capture.onError = { msg in Task { @MainActor in self.lastError = msg } }
        capture.onInterruption = { msg in Task { @MainActor in self.interruption = msg } }
        capture.onQRCode = { [weak self] code in self?.handleQR(code) }
        capture.onRotationNeeded = { [weak self] in Task { @MainActor in self.map { $0.apply($0.config) } } }

        sender.onNeedKeyframe = { [pipeline] in pipeline.requestKeyframe() }
        sender.onControl = { [weak self] c in Task { @MainActor in self?.handle(c) } }
        sender.onConnectionChange = { [weak self] conn in
            Task { @MainActor in
                guard let self else { return }
                if let conn { self.link = .connected(conn.kind, self.macName); self.syncDraftIfNeeded() } else {
                    self.link = .waiting; self.prompter = nil; self.scriptAvailable = false
                    self.macRecording = false; self.updateRotationHold()
                }
            }
        }
        server.onConnection = { [sender] conn in sender.attach(conn) }
        server.onListenerError = { msg in Task { @MainActor in self.lastError = msg } }
        server.onListenersReady = { Task { @MainActor in
            if self.lastError?.contains("connection unavailable") == true { self.lastError = nil }
        } }
        do { try server.start() } catch { lastError = "Network: \(error.localizedDescription)" }

        apply(config)
        capture.start()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.thermalChanged() }
        }
    }

    private func handle(_ c: ControlMessage) {
        switch c {
        case .config(let cfg): apply(cfg)
        case .control(let k):
            if let s = k.skinSmoothing { pipeline.skin.setStrength(s) }
            capture.apply(k)
        case .backup(let start): setBackup(start)
        case .recording(let on):
            macRecording = on
            updateRotationHold()
        case .pairOverUSB(let rec):
            // Accept a pairing key only over the cable (USB is trusted; Wi-Fi peers must already be paired).
            guard case .connected(.usb, _) = link else { break }
            if !pairings.contains(rec) { savePairing(rec, message: "Wi-Fi ready — paired with \(rec.macName) over USB") }
        case .prompter(let p):
            prompterAnchor = Date()
            prompter = p.showOnPhone && !p.text.isEmpty ? p : nil
            scriptAvailable = p.scriptAvailable ?? !p.text.isEmpty
        default: break
        }
    }

    private func apply(_ cfg: StreamConfig) {
        let previous = config
        config = cfg
        sender.targetBitrateKbps = cfg.bitrateKbps
        capture.apply(cfg) { [pipeline, capture] rotated in
            guard let rotated else { return }
            let out = CanvasGeometry.outputSize(source: rotated, canvas: cfg.canvas)
            let rotation = capture.activeRotation
            let coverage = CanvasGeometry.coverage(source: rotated, canvas: cfg.canvas)
            pipeline.reconfigure(config: cfg, source: rotated, output: out)
            Task { @MainActor in
                self.outputSize = out; self.rotation = rotation
                self.orientationHint = coverage >= 0.5 ? nil : Self.hint(for: cfg)
                self.sendStatus()   // tell the Mac right away, not at the next 1 s tick
            }
        }
        if cfg.localBackup != previous.localBackup { setBackup(cfg.localBackup) }
    }

    private func setBackup(_ on: Bool) {
        pipeline.setBackup(on) { [weak self] result in
            Task { @MainActor in
                if case .failure(let e) = result { self?.lastError = "Backup: \(e)" }
            }
        }
        backupRecording = on
        updateRotationHold()
    }

    private static func hint(for cfg: StreamConfig) -> String {
        let shape = cfg.canvas.isPortrait ? "upright" : "sideways"
        switch cfg.mount {
        case .auto?: return "\(cfg.canvas.ratioText) needs the phone \(shape) — turn it for full quality"
        case nil: return "\(cfg.canvas.ratioText) is cropped from this angle"
        default: return "\(cfg.canvas.ratioText) is cropped — set the mount to \(shape) on the Mac"
        }
    }

    /// Keep the orientation fixed while anything is being recorded (Mac take or phone backup).
    private func updateRotationHold() { capture.holdRotation = macRecording || backupRecording }

    private func tick() {
        fps = pipeline.measuredFPS
        kbps = sender.measuredKbps
        let thermal: ThermalLevel = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
        let state = UIDevice.current.batteryState
        self.thermal = thermal
        battery = Double(max(0, UIDevice.current.batteryLevel))
        charging = state == .charging || state == .full
        sendStatus()
    }

    private func sendStatus() {
        let live = capture.liveValues
        sender.sendStatus(PhoneStatus(battery: battery, charging: charging,
                                      thermal: thermal, fps: fps, bitrateKbps: kbps, width: outputSize.width, height: outputSize.height,
                                      cameraID: capture.device?.uniqueID, backupRecording: backupRecording,
                                      iso: live?.iso, shutter: live?.shutter, lensPosition: live?.lens, temperature: live?.temperature, zoom: live?.zoom,
                                      rotation: rotation, deviceRotation: capture.deviceAngle))
    }

    /// At `.critical` the system will soon stop the camera; drop to 30 fps to stay alive and tell the Mac.
    private func thermalChanged() {
        if ProcessInfo.processInfo.thermalState == .critical, config.fps > 30 {
            var c = config; c.fps = 30
            apply(c)
            sender.connection?.send(control: .error(RemoteError(code: "thermal", message: "iPhone is very hot — reduced to 30 fps")))
        }
    }

    // MARK: Pairing

    /// Script text to start the editor with: what's showing, else this phone's draft.
    var scriptForEditing: String { prompter?.text ?? scriptDraft }

    /// Save a script written on the phone; when connected it replaces the Mac's script and is shown here.
    func saveScript(_ text: String) {
        scriptDraft = text
        UserDefaults.standard.set(text, forKey: "phone.scriptDraft")
        draftUnsynced = true
        syncDraftIfNeeded(show: true)
    }

    private func syncDraftIfNeeded(show: Bool = false) {
        guard draftUnsynced, let conn = sender.connection else { return }
        conn.send(control: .prompterText(scriptDraft))
        draftUnsynced = false
        if show && !scriptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { conn.send(control: .prompterCommand(.show)) }
    }

    /// Teleprompter control from the phone; the Mac applies it and sends back the new state.
    func prompterCommand(_ cmd: PrompterCommand) {
        sender.connection?.send(control: .prompterCommand(cmd))
    }
    func prompterSeek(_ p: Double) { sender.connection?.send(control: .prompterSeek(p)) }

    /// Back in the foreground: iOS may have torn down the listeners while suspended.
    func didBecomeActive() { server.restartListeners() }

    func handleQR(_ code: String) {
        guard scanning, let url = URL(string: code) else { return }
        handlePairURL(url)
    }

    func handlePairURL(_ url: URL) {
        guard let rec = PairingRecord(url: url) else { pairMessage = "Not a CameraLink pairing code"; return }
        savePairing(rec, message: "Paired with \(rec.macName)")
        scanning = false
    }

    private func savePairing(_ rec: PairingRecord, message: String) {
        do {
            try PairingStore.save(rec)   // replaces any older key from the same Mac
            pairings = PairingStore.all()
            server.updatePairings(pairings)
            pairMessage = message
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            Task { try? await Task.sleep(nanoseconds: 4_000_000_000); if self.pairMessage == message { self.pairMessage = nil } }
        } catch {
            pairMessage = "Could not save pairing: \(error.localizedDescription)"
        }
    }

    func unpair(_ rec: PairingRecord) {
        PairingStore.remove(macID: rec.macID)
        pairings = PairingStore.all()
        server.updatePairings(pairings)
    }
}

/// Video-queue side of the pipeline (not main-actor): transform, encode, send, back up.
final class Pipeline: @unchecked Sendable {
    private let sender: SenderLink
    private let lock = NSLock()
    private var encoder: VideoEncoder?
    private var transformer: FrameTransformer?
    let skin = SkinSmoother()
    private var crop: IntRect?
    private var output = IntSize(width: 1080, height: 1920)
    private var backup: MovieRecorder?
    private var backupWanted = false
    private var audioFormatSent = false
    private var frameTimes: [CFAbsoluteTime] = []
    private let backupQueue = DispatchQueue(label: "camlink.backup")

    init(sender: SenderLink) { self.sender = sender }

    var measuredFPS: Double {
        lock.lock(); defer { lock.unlock() }
        let now = CFAbsoluteTimeGetCurrent()
        frameTimes.removeAll { now - $0 > 1 }
        return Double(frameTimes.count)
    }

    func reconfigure(config: StreamConfig, source: IntSize, output out: IntSize) {
        lock.lock(); defer { lock.unlock() }
        encoder?.invalidate()
        let needsTransform = !CanvasGeometry.isPassthrough(source: source, canvas: config.canvas)
        crop = needsTransform ? CanvasGeometry.cropRect(source: source, canvas: config.canvas) : nil
        transformer = needsTransform ? (try? FrameTransformer()) : nil
        output = out
        audioFormatSent = false
        do {
            encoder = try VideoEncoder(settings: .init(codec: config.codec, width: out.width, height: out.height, fps: config.fps,
                                                       bitrateKbps: config.bitrateKbps, hdr10: config.hdr && config.codec == .hevc)) { [weak self] sample in
                self?.sender.sendVideo(sample)
                self?.writeBackup(sample)
            }
        } catch {
            Log.media.error("encoder: \(String(describing: error))")
        }
        // A new format means the backup file must roll over.
        if backup != nil { finishBackup(); backupWanted = true }
    }

    func requestKeyframe() { lock.lock(); encoder?.requestKeyframe(); lock.unlock() }

    func handleVideo(_ sample: CMSampleBuffer) {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        lock.lock()
        let enc = encoder, tr = transformer, crop = crop, out = output
        frameTimes.append(CFAbsoluteTimeGetCurrent())
        lock.unlock()
        // Only spend power encoding when someone is watching or recording.
        guard let enc, sender.isConnected || backupWanted else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        var frame = pb
        if let tr, let crop {
            guard let t = try? tr.transform(pb, crop: crop, output: out) else { return }
            frame = t
        }
        // Skin smoothing runs on the final-size frame (fewer pixels than the sensor frame).
        enc.encode(skin.process(frame), pts: pts, duration: CMSampleBufferGetDuration(sample))
    }

    func handleAudio(_ sample: CMSampleBuffer, clock: CMClock?) {
        guard sender.isConnected, let pcm = AudioUtils.interleavedInt16(from: sample) else { return }
        if !audioFormatSent {
            sender.sendAudioFormat(.init(sampleRate: UInt32(pcm.sampleRate), channels: UInt8(pcm.channels)))
            audioFormatSent = true
        }
        var pts = CMSampleBufferGetPresentationTimeStamp(sample)
        if let clock { pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()) }
        sender.sendAudio(.init(ptsNanos: HostClock.nanos(pts), samples: pcm.data))
        backupQueue.async { self.backup?.appendAudio(sample) }
    }

    // MARK: Backup (same encoded samples → MOV in Documents, visible in Files / Finder)

    func setBackup(_ on: Bool, completion: @escaping (Result<URL?, Error>) -> Void) {
        lock.lock(); backupWanted = on; lock.unlock()
        if !on { finishBackup(completion: completion) } else { requestKeyframe(); completion(.success(nil)) }
    }

    private func writeBackup(_ sample: CMSampleBuffer) {
        backupQueue.async { [self] in
            guard backupWanted else { return }
            if backup == nil {
                guard sample.isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sample) else { return }
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
                let url = docs.appendingPathComponent("CameraLink \(f.string(from: Date())).mov")
                backup = try? MovieRecorder(.init(url: url, videoFormat: fmt, audioFormat: nil))
            }
            backup?.appendVideo(sample)
        }
    }

    private func finishBackup(completion: ((Result<URL?, Error>) -> Void)? = nil) {
        backupQueue.async { [self] in
            guard let b = backup else { completion?(.success(nil)); return }
            backup = nil
            Task {
                do { completion?(.success(try await b.finish())) } catch { completion?(.failure(error)) }
            }
        }
    }
}
