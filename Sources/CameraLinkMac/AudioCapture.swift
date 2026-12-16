import Foundation
import AVFoundation
import Observation
import CameraLinkMedia

/// Mac-side audio: lists inputs (built-in, USB, Bluetooth, aggregate devices), captures the selected one,
/// meters it, optionally monitors it, and hands Mac-host-clock sample buffers to the recorder.
@MainActor @Observable
final class AudioCapture: NSObject {
    struct Input: Identifiable, Hashable { var id: String; var name: String; var transport: String }

    /// Special source id meaning "use the iPhone's microphone (sent over the link)".
    static let phoneMicID = "__iphone__"

    private(set) var inputs: [Input] = []
    var selectedID: String = UserDefaults.standard.string(forKey: "audioInput") ?? "" {
        didSet { UserDefaults.standard.set(selectedID, forKey: "audioInput"); restart() }
    }
    var monitorEnabled = false { didSet { applyMonitor() } }
    var monitorVolume: Float = 0.8 { didSet { applyMonitor() } }
    /// User trim for device latency (e.g. Bluetooth mics), applied when recording. Positive = audio later.
    var avOffsetMs: Double = UserDefaults.standard.double(forKey: "avOffsetMs") {
        didSet { UserDefaults.standard.set(avOffsetMs, forKey: "avOffsetMs") }
    }
    var sampleRate: Double = 48000 { didSet { restart() } }
    private(set) var level = AudioLevel.silent
    private(set) var peakHold: Float = -120
    private(set) var error: String?
    private(set) var formatDescription: CMFormatDescription?

    var usesPhoneMic: Bool { selectedID == Self.phoneMicID }

    /// Called on the capture queue with buffers already converted to the host clock.
    nonisolated(unsafe) var onSample: ((CMSampleBuffer) -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let preview = AVCaptureAudioPreviewOutput()
    private let queue = DispatchQueue(label: "camlink.audio", qos: .userInteractive)
    private var discovery: AVCaptureDevice.DiscoverySession!

    override init() {
        super.init()
        output.setSampleBufferDelegate(self, queue: queue)
        discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshInputs() }
        }
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshInputs(); self?.restart() }
        }
    }

    func start() {
        refreshInputs()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: restart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                Task { @MainActor in ok ? self.restart() : (self.error = "Microphone access denied — enable it in System Settings → Privacy & Security → Microphone.") }
            }
        default:
            error = "Microphone access denied — enable it in System Settings → Privacy & Security → Microphone."
        }
    }

    func refreshInputs() {
        inputs = discovery.devices.map { d in
            let t: String
            switch d.transportType {
            case Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn): t = "Built-in"
            case Int32(bitPattern: kAudioDeviceTransportTypeUSB): t = "USB"
            case Int32(bitPattern: kAudioDeviceTransportTypeBluetooth), Int32(bitPattern: kAudioDeviceTransportTypeBluetoothLE): t = "Bluetooth"
            case Int32(bitPattern: kAudioDeviceTransportTypeAggregate): t = "Aggregate"
            case Int32(bitPattern: kAudioDeviceTransportTypeVirtual): t = "Virtual"
            default: t = "Other"
            }
            return Input(id: d.uniqueID, name: d.localizedName, transport: t)
        }
        if selectedID.isEmpty || (selectedID != Self.phoneMicID && !inputs.contains { $0.id == selectedID }) {
            selectedID = AVCaptureDevice.default(for: .audio)?.uniqueID ?? inputs.first?.id ?? ""
        }
    }

    private func restart() {
        let id = selectedID
        let rate = sampleRate
        queue.async { [self] in
            guard id != Self.phoneMicID, let device = AVCaptureDevice(uniqueID: id) else {
                // Phone mic (or nothing) selected: the Mac capture session is not needed.
                if session.isRunning { session.stopRunning() }
                Task { @MainActor in self.formatDescription = nil; self.level = .silent }
                return
            }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            var failure: String?
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw NSError(domain: "audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot add input"]) }
                session.addInput(input)
                // Normalize to Float32 interleaved at the chosen rate; channel count follows the device (max 2).
                let channels = min(2, Int(device.activeFormat.formatDescription.audioChannelLayout?.numberOfChannels ?? 1))
                output.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                        AVNumberOfChannelsKey: max(1, channels), AVLinearPCMBitDepthKey: 32,
                                        AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
                if session.canAddOutput(output) { session.addOutput(output) }
                if session.canAddOutput(preview) { session.addOutput(preview) }
            } catch {
                failure = "Audio input: \(error.localizedDescription)"
            }
            session.commitConfiguration()
            if failure == nil && !session.isRunning { session.startRunning() }
            Task { @MainActor in self.error = failure; self.applyMonitor() }
        }
    }

    private func applyMonitor() {
        preview.volume = monitorEnabled ? monitorVolume : 0
    }

    nonisolated private func publish(level l: AudioLevel, format: CMFormatDescription?) {
        Task { @MainActor in
            self.level = l
            self.peakHold = max(l.peakDB, self.peakHold - 1.5)
            if self.formatDescription == nil || !(self.formatDescription.map { CMFormatDescriptionEqual($0, otherFormatDescription: format) } ?? false) {
                self.formatDescription = format
            }
        }
    }

    /// Meter from any source (used for phone-mic audio too).
    func meter(_ sample: CMSampleBuffer) {
        let l = AudioUtils.level(of: sample)
        level = l
        peakHold = max(l.peakDB, peakHold - 1.5)
    }
}

extension AudioCapture: AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Samples are stamped in the session's synchronization clock; convert to the host clock so they share
        // a timeline with the (clock-synced) phone video.
        var sample = sampleBuffer
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let syncClock = session.synchronizationClock {
            let hostPTS = CMSyncConvertTime(pts, from: syncClock, to: CMClockGetHostTimeClock())
            if hostPTS.isValid, abs((hostPTS - pts).seconds) > 0.000_5 {
                var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sampleBuffer), presentationTimeStamp: hostPTS, decodeTimeStamp: .invalid)
                var out: CMSampleBuffer?
                if CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out) == noErr, let out {
                    sample = out
                }
            }
        }
        onSample?(sample)
        let now = Date()
        if now.timeIntervalSince(lastMeterUpdateUnsafe) > 0.05 {
            lastMeterUpdateUnsafe = now
            publish(level: AudioUtils.level(of: sample), format: CMSampleBufferGetFormatDescription(sample))
        }
    }

    nonisolated private var lastMeterUpdateUnsafe: Date {
        get { meterClock.value }
        set { meterClock.value = newValue }
    }
}

/// Capture-queue-only state.
private final class MeterClock: @unchecked Sendable { var value = Date.distantPast }
private let meterClock = MeterClock()
