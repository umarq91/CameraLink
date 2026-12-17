import Foundation
import AVFoundation
import AppKit
import Observation
import CameraLinkTransport
import CameraLinkMedia

/// Central state for the Mac app. Owns the subsystems and routes media between them:
///
///   phone ─▶ ReceiverSession ─┬─▶ decoded frames ─▶ preview layer, virtual camera, analyzer
///                             ├─▶ compressed samples ─▶ TakeRecorder (passthrough)
///                             └─▶ phone-mic PCM ─────▶ TakeRecorder (if phone mic selected)
///   Mac mic ─▶ AudioCapture ───────────────────────────▶ TakeRecorder (if a Mac input selected)
@MainActor @Observable
final class AppModel {
    let connection = ConnectionManager()
    let audio = AudioCapture()
    let recorder = TakeRecorder()
    let obs = OBSClient()
    let preview = PreviewRenderer()
    let extensionInstaller = ExtensionInstaller()
    let prompter = PrompterController()
    @ObservationIgnored let vcam = VirtualCameraFeeder()
    @ObservationIgnored let analyzer = FrameAnalyzer()

    private(set) var hello: Hello?
    private(set) var status: PhoneStatus?
    private(set) var stats = ReceiverSession.Stats()
    private(set) var analysis = FrameAnalyzer.Result()
    private(set) var remoteError: String?

    var config: StreamConfig = AppModel.loadConfig() {
        didSet {
            // Platform safe zones are for vertical video; switch to a guide that means something on a wide frame.
            if !config.canvas.isPortrait, guide.verticalOnly { guide = .titleSafe }
            saveConfig(); pushConfig()
        }
    }
    var control = CameraControl()
    var guide: FramingGuide = .reels
    var showGrid = true
    var showCenter = false
    var showFaceGuide = true { didSet { analyzer.faceDetection = showFaceGuide } }
    var virtualCameraEnabled = true
    var presets: [RecordingPreset] = PresetLibrary.load()
    var selectedPresetID: UUID?
    var showPairing = false
    var showOBSWizard = false
    var takeNotes = ""

    var cameras: [CameraInfo] { hello?.cameras ?? [] }
    var currentCamera: CameraInfo? { cameras.first { $0.id == config.cameraID } ?? cameras.first }
    var isConnected: Bool { connection.phase == .connected }

    init() {
        connection.onSession = { [weak self] s in self?.wire(s) }
        connection.onSessionEnded = { [weak self] reason in
            guard let self else { return }
            self.preview.showDisconnected()
            self.recorder.rollSegment(reason: "link dropped: \(reason ?? "?")")
            self.stats = .init()
        }
        recorder.requestKeyframe = { [weak self] in self?.connection.session?.send(.requestKeyframe) }
        prompter.send = { [weak self] m in self?.connection.session?.send(m) }
        audio.onSample = { [weak self] s in self?.recorder.appendAudio(s) }
        analyzer.onResult = { [weak self] r in Task { @MainActor in self?.analysis = r } }
        recorder.setAudioOffset(ms: audio.avOffsetMs)
        // Tell the phone while a take is under way (countdown included) so it keeps its orientation.
        recorder.onStateChange = { [weak self] st in
            guard let self else { return }
            let active = st != .idle
            if active != self.phoneRecordingFlag { self.phoneRecordingFlag = active; self.connection.session?.send(.recording(active)) }
        }
        // Don't wait for a window: if macOS restores none, the app must still find and connect to the phone.
        Task { @MainActor [weak self] in self?.start() }
    }
    @ObservationIgnored private var phoneRecordingFlag = false

    @ObservationIgnored private var started = false

    /// Starts discovery and connections. Called from init (so it never depends on a window being restored)
    /// and again from the main window's onAppear; only the first call does anything.
    func start() {
        guard !started else { return }
        started = true
        connection.start()
        // In automated E2E runs the phone mic is used, so don't trigger the Mac microphone prompt.
        if !ProcessInfo.processInfo.arguments.contains("--e2e-phone-audio") { audio.start() }
        E2ETest.runIfRequested(self)
    }

    // MARK: Session wiring

    private func wire(_ s: ReceiverSession) {
        hello = nil; status = nil; remoteError = nil
        // ConnectionManager installed its own hello handler (phase → connected); chain onto it.
        let managerHello = s.onHello
        s.onHello = { [weak self, weak s] h in
            managerHello?(h)
            Task { @MainActor in
                guard let self else { return }
                self.hello = h
                if self.config.cameraID == nil || !h.cameras.contains(where: { $0.id == self.config.cameraID }) {
                    self.config.cameraID = h.cameras.first(where: { $0.position == .back && $0.lens == .wide })?.id ?? h.cameras.first?.id
                }
                self.syncFlags()
                s?.send(.config(self.effectiveConfig))
                s?.send(.control(CameraControl(skinSmoothing: self.smoothSkin ? self.smoothSkinAmount : 0)))
                self.prompter.resend()
                if self.recorder.state != .idle { s?.send(.recording(true)) }
            }
        }
        s.onStatus = { [weak self] st in Task { @MainActor in self?.status = st } }
        s.onStats = { [weak self] st in Task { @MainActor in self?.stats = st } }
        s.onPrompterSeek = { [weak self] p in Task { @MainActor in self?.prompter.seek(to: p) } }
        s.onPrompterText = { [weak self] t in Task { @MainActor in self?.prompter.replaceScriptFromPhone(t) } }
        s.onPrompterCommand = { [weak self] cmd in Task { @MainActor in self?.prompter.handle(cmd) } }
        s.onRemoteError = { [weak self] e in Task { @MainActor in self?.remoteError = e.message } }
        let preview = self.preview, vcam = self.vcam, analyzer = self.analyzer
        s.onDecodedFrame = { [weak self] pb, pts in
            preview.enqueue(pb, pts: pts)
            analyzer.submit(pb)
            if self?.vcamEnabledUnsafe == true { vcam.push(pb, pts: pts) }
        }
        let recorder = self.recorder
        s.onCompressedSample = { sample in recorder.appendVideo(sample) }
        s.onPhoneAudio = { [weak self] sample in
            guard let self else { return }
            // Learn the phone's audio format right here, on the media queue: a take that starts before the next
            // main-thread hop must still get an audio track.
            let fmt = CMSampleBufferGetFormatDescription(sample)
            self.phoneAudioFormatUnsafe = fmt
            if self.phoneMicSelectedUnsafe { recorder.setAudioFormat(fmt); recorder.appendAudio(sample) }
            Task { @MainActor in
                guard self.audio.usesPhoneMic else { return }
                self.audio.meter(sample)
            }
        }
    }

    /// Snapshot flags readable from media queues.
    @ObservationIgnored nonisolated(unsafe) private var vcamEnabledUnsafe = true
    @ObservationIgnored nonisolated(unsafe) private var phoneMicSelectedUnsafe = false
    /// Last audio format the phone sent (media queue writes, main reads at record start).
    @ObservationIgnored nonisolated(unsafe) private var phoneAudioFormatUnsafe: CMFormatDescription?

    func syncFlags() {
        vcamEnabledUnsafe = virtualCameraEnabled
        phoneMicSelectedUnsafe = audio.usesPhoneMic
    }

    /// The config actually sent: phone audio follows the audio-source selection; capture height follows the canvas.
    var effectiveConfig: StreamConfig {
        var c = config
        c.phoneAudio = audio.usesPhoneMic
        if let cam = currentCamera, c.canvas.requiredCaptureHeight > c.captureHeight || cam.maxFPS(atHeight: c.captureHeight) == 0 {
            c.captureHeight = cam.maxFPS(atHeight: c.canvas.requiredCaptureHeight) > 0 ? c.canvas.requiredCaptureHeight : 1080
        }
        if let cam = currentCamera {
            let maxFPS = cam.maxFPS(atHeight: c.captureHeight)
            if maxFPS > 0 { c.fps = min(c.fps, Int(maxFPS)) }
        }
        return c
    }

    func pushConfig() {
        syncFlags()
        if recorder.state == .recording || recorder.state == .paused {
            // A format change mid-take is handled by segment rollover; allowed but noted.
            Log.app.info("config changed during recording → new segment")
        }
        connection.session?.send(.config(effectiveConfig))
    }

    func send(_ c: CameraControl) {
        connection.session?.send(.control(c))
    }

    /// Subtle skin smoothing (face-only, done on the phone). Remembered; re-sent whenever a phone connects.
    var smoothSkin: Bool = UserDefaults.standard.object(forKey: "look.smoothSkin") as? Bool ?? false {
        didSet { UserDefaults.standard.set(smoothSkin, forKey: "look.smoothSkin"); sendLook() }
    }
    /// 0.2 … 0.8; default ≈ "subtle".
    var smoothSkinAmount: Double = UserDefaults.standard.object(forKey: "look.smoothSkinAmount") as? Double ?? 0.4 {
        didSet { UserDefaults.standard.set(smoothSkinAmount, forKey: "look.smoothSkinAmount") }
    }
    func sendLook() { send(CameraControl(skinSmoothing: smoothSkin ? smoothSkinAmount : 0)) }

    // MARK: Presets

    func apply(_ preset: RecordingPreset) {
        selectedPresetID = preset.id
        var s = preset.stream
        s.cameraID = config.cameraID
        config = s
        recorder.container = preset.container
        guide = preset.guide
        if let a = preset.audioInputID { audio.selectedID = a }
    }

    func saveCurrentAsPreset(named name: String) {
        var p = RecordingPreset(name: name, stream: config, container: recorder.container, audioInputID: audio.selectedID, guide: guide)
        p.stream.cameraID = nil
        presets.append(p)
        PresetLibrary.saveUser(presets)
        selectedPresetID = p.id
    }

    func deletePreset(_ p: RecordingPreset) {
        guard !p.builtIn else { return }
        presets.removeAll { $0.id == p.id }
        PresetLibrary.saveUser(presets)
    }

    // MARK: Recording

    func toggleRecord() {
        switch recorder.state {
        case .idle: startRecording()
        case .countdown: recorder.cancelCountdown()
        case .recording, .paused: Task { await recorder.stop() }
        case .finishing: break
        }
    }

    func togglePause() {
        switch recorder.state {
        case .recording: recorder.pause()
        case .paused: recorder.resume()
        default: break
        }
    }

    func startRecording() {
        guard isConnected else { return }
        syncFlags()
        recorder.setAudioOffset(ms: audio.avOffsetMs)
        let preset = presets.first { $0.id == selectedPresetID }?.name
        let meta = TakeMetadata(id: UUID(), name: "", project: recorder.project, created: Date(), duration: 0, files: [],
                                notes: takeNotes, preset: preset, width: stats.width, height: stats.height,
                                codec: stats.codec == .hevc ? "HEVC" : "H.264", fps: effectiveConfig.fps,
                                audioSource: audio.usesPhoneMic ? "iPhone microphone" : (audio.inputs.first { $0.id == audio.selectedID }?.name ?? "none"),
                                status: .recording)
        recorder.startWithCountdown(metadata: meta, audioFormat: audio.usesPhoneMic ? phoneAudioFormatUnsafe : audio.formatDescription)
    }

    // MARK: Persistence

    private static func loadConfig() -> StreamConfig {
        guard let d = UserDefaults.standard.data(forKey: "streamConfig"), var c = try? JSONDecoder().decode(StreamConfig.self, from: d) else { return StreamConfig() }
        if c.mount == nil {
            // Saved by an older build, where the mount was the canvas rotation: upright → Auto, others stay fixed.
            c.mount = switch c.canvas.rotation { case 0: .sideways; case 180: .sidewaysFlipped; case 270: .upsideDown; default: .auto }
        }
        return c
    }

    private func saveConfig() {
        if let d = try? JSONEncoder().encode(config) { UserDefaults.standard.set(d, forKey: "streamConfig") }
    }
}
