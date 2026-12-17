import Foundation
import AVFoundation
import UIKit
import CameraLinkMedia

/// Owns the AVCaptureSession: camera discovery, format/frame-rate selection, physical rotation to the
/// canvas orientation, stabilization, and every manual control. Video and audio sample buffers are
/// delivered to `videoHandler` / `audioHandler` on dedicated queues.
///
/// Portrait is produced by `AVCaptureConnection.videoRotationAngle` on the *data output*, which makes the
/// capture pipeline hand us physically rotated buffers (e.g. 1080×1920) — not a metadata flag.
final class CaptureController: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "camlink.capture.session")
    let videoQueue = DispatchQueue(label: "camlink.capture.video", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "camlink.capture.audio", qos: .userInteractive)

    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private(set) var device: AVCaptureDevice?
    private(set) var appliedConfig: StreamConfig?

    // Orientation. Apple's rotation coordinator reports how the phone is held (horizon-level angle, already
    // debounced to real orientations; lying flat keeps the last one). With the Auto mount we follow it.
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var pendingRotation: DispatchWorkItem?
    /// How the phone is held right now (0/90/180/270), nil until known. Session queue.
    private(set) var deviceAngle: Int?
    /// Rotation the data output is using.
    private(set) var activeRotation = 90
    /// While a take records, the frame size must not change: keep the current rotation (fixed mounts still apply).
    var holdRotation = false {
        didSet { if !holdRotation { sessionQueue.async { self.scheduleRotationCheck(after: 0.1) } } }
    }
    /// The phone turned and the stream should be rebuilt in the new orientation (called on the session queue).
    var onRotationNeeded: (() -> Void)?

    var videoHandler: ((CMSampleBuffer) -> Void)?
    var audioHandler: ((CMSampleBuffer) -> Void)?
    var onQRCode: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onInterruption: ((String?) -> Void)?

    private let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera, .builtInTrueDepthCamera, .builtInTripleCamera, .builtInDualWideCamera],
        mediaType: .video, position: .unspecified)

    override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(interrupted(_:)), name: AVCaptureSession.wasInterruptedNotification, object: session)
        nc.addObserver(self, selector: #selector(interruptionEnded(_:)), name: AVCaptureSession.interruptionEndedNotification, object: session)
        nc.addObserver(self, selector: #selector(runtimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: session)
    }

    // MARK: Capabilities

    var cameras: [CameraInfo] {
        discovery.devices.map { d in
            var formats: [String: CameraFormatInfo] = [:]
            for f in d.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                guard (dims.width == 1920 && dims.height == 1080) || (dims.width == 3840 && dims.height == 2160) else { continue }
                let maxFPS = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                let key = "\(dims.width)x\(dims.height)"
                let existing = formats[key]
                formats[key] = CameraFormatInfo(width: Int(dims.width), height: Int(dims.height),
                                                maxFPS: max(existing?.maxFPS ?? 0, maxFPS),
                                                hdr: (existing?.hdr ?? false) || f.isVideoHDRSupported)
            }
            let fmt = d.activeFormat
            return CameraInfo(id: d.uniqueID, name: Self.name(for: d), position: d.position == .front ? .front : .back,
                              lens: Self.lens(for: d), formats: formats.values.sorted { $0.height < $1.height },
                              minZoom: Double(d.minAvailableVideoZoomFactor), maxZoom: Double(min(d.maxAvailableVideoZoomFactor, 15)),
                              hasTorch: d.hasTorch, manualFocus: d.isLockingFocusWithCustomLensPositionSupported,
                              manualExposure: d.isExposureModeSupported(.custom),
                              minISO: Double(fmt.minISO), maxISO: Double(fmt.maxISO),
                              minShutter: fmt.minExposureDuration.seconds, maxShutter: min(fmt.maxExposureDuration.seconds, 0.5))
        }
    }

    static func lens(for d: AVCaptureDevice) -> LensKind {
        switch d.deviceType {
        case .builtInUltraWideCamera: .ultraWide
        case .builtInWideAngleCamera: .wide
        case .builtInTelephotoCamera: .telephoto
        case .builtInTrueDepthCamera: .trueDepth
        case .builtInTripleCamera: .triple
        case .builtInDualWideCamera, .builtInDualCamera: .dual
        default: .other
        }
    }

    static func name(for d: AVCaptureDevice) -> String {
        let side = d.position == .front ? "Front" : "Back"
        switch d.deviceType {
        case .builtInUltraWideCamera: return "\(side) Ultra Wide (0.5×)"
        case .builtInWideAngleCamera: return "\(side) Wide (1×)"
        case .builtInTelephotoCamera: return "\(side) Telephoto"
        case .builtInTrueDepthCamera: return "Front TrueDepth"
        case .builtInTripleCamera: return "Back Auto (all lenses)"
        case .builtInDualWideCamera: return "Back Auto (wide + ultra wide)"
        default: return d.localizedName
        }
    }

    // MARK: Configuration

    func start() {
        sessionQueue.async { [self] in
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() { sessionQueue.async { self.session.stopRunning() } }

    /// Applies a stream config. Returns (on the session queue) the rotated capture size actually delivered.
    func apply(_ config: StreamConfig, completion: @escaping (IntSize?) -> Void) {
        sessionQueue.async { [self] in
            completion(configure(config))
        }
    }

    private func configure(_ config: StreamConfig) -> IntSize? {
        let wanted = discovery.devices.first { $0.uniqueID == config.cameraID }
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        guard let dev = wanted else { onError?("No camera available"); return nil }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .inputPriority

        if videoInput?.device != dev {
            if let vi = videoInput { session.removeInput(vi) }
            do {
                let input = try AVCaptureDeviceInput(device: dev)
                guard session.canAddInput(input) else { onError?("Cannot use \(dev.localizedName)"); return nil }
                session.addInput(input)
                videoInput = input
            } catch {
                onError?("Camera: \(error.localizedDescription)"); return nil
            }
        }
        device = dev
        observeRotation(of: dev)

        if !session.outputs.contains(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(videoOutput) else { onError?("Cannot add video output"); return nil }
            session.addOutput(videoOutput)
        }

        // Format: sensor mode with the requested height and frame rate; prefer 10-bit for HDR.
        let height = config.captureHeight >= 2160 ? 2160 : 1080
        let width = height == 2160 ? 3840 : 1920
        let candidates = dev.formats.filter {
            let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return d.width == width && d.height == height &&
                $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(config.fps) - 0.01 }
        }
        let tenBit = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let chosen = (config.hdr ? candidates.first { CMFormatDescriptionGetMediaSubType($0.formatDescription) == tenBit } : nil)
            ?? candidates.first { CMFormatDescriptionGetMediaSubType($0.formatDescription) != tenBit && !$0.isVideoBinned }
            ?? candidates.first
            ?? dev.formats.last { CMVideoFormatDescriptionGetDimensions($0.formatDescription).height <= Int32(height) }
        guard let format = chosen else { onError?("No \(height)p format"); return nil }
        let maxFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        let fps = min(Double(config.fps), maxFPS)
        do {
            try dev.lockForConfiguration()
            dev.activeFormat = format
            let dur = CMTime(value: 1000, timescale: CMTimeScale(fps * 1000))
            dev.activeVideoMinFrameDuration = dur
            dev.activeVideoMaxFrameDuration = dur
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if format.isVideoHDRSupported {
                dev.automaticallyAdjustsVideoHDREnabled = false
                dev.isVideoHDREnabled = config.hdr
            }
            dev.unlockForConfiguration()
        } catch {
            onError?("Configure camera: \(error.localizedDescription)")
        }

        let pixelFormat = CMFormatDescriptionGetMediaSubType(format.formatDescription) == tenBit && config.hdr
            ? tenBit : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]

        if let conn = videoOutput.connection(with: .video) {
            let rotation = resolveRotation(config)
            let angle = CGFloat(rotation)
            if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle; activeRotation = rotation }
            else { onError?("Rotation \(Int(angle))° unsupported") }
            if conn.isVideoStabilizationSupported {
                conn.preferredVideoStabilizationMode = switch config.stabilization {
                case .off: .off
                case .standard: .standard
                case .cinematic: .cinematic
                case .auto: .auto
                }
            }
            // Front camera: record un-mirrored (text reads correctly); the on-phone preview mirrors itself.
            if conn.isVideoMirroringSupported { conn.automaticallyAdjustsVideoMirroring = false; conn.isVideoMirrored = false }
        }

        configureAudio(enabled: config.phoneAudio)
        appliedConfig = config
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return CanvasGeometry.rotatedSize(sensor: IntSize(width: Int(dims.width), height: Int(dims.height)), rotation: activeRotation)
    }

    /// The rotation for a config: a fixed mount wins; Auto follows the phone unless a take holds it.
    /// An older Mac sends no mount: use the canvas's own rotation, as before.
    private func resolveRotation(_ config: StreamConfig) -> Int {
        config.resolvedRotation(deviceAngle: deviceAngle, heldRotation: holdRotation && appliedConfig != nil ? activeRotation : nil)
    }

    private func observeRotation(of dev: AVCaptureDevice) {
        guard rotationCoordinator?.device != dev else { return }
        let coord = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
        rotationCoordinator = coord
        deviceAngle = Mount.snap(Int(coord.videoRotationAngleForHorizonLevelCapture.rounded()))
        rotationObservation = coord.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
            let a = Mount.snap(Int(c.videoRotationAngleForHorizonLevelCapture.rounded()))
            self?.sessionQueue.async {
                guard let self, a != self.deviceAngle else { return }
                self.deviceAngle = a
                // Wait a moment: someone turning the phone passes through angles they don't mean to keep.
                self.scheduleRotationCheck(after: 0.6)
            }
        }
    }

    private func scheduleRotationCheck(after delay: Double) {
        pendingRotation?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let cfg = self.appliedConfig, !self.holdRotation, cfg.mount == .auto,
                  self.resolveRotation(cfg) != self.activeRotation else { return }
            self.onRotationNeeded?()
        }
        pendingRotation = work
        sessionQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func configureAudio(enabled: Bool) {
        if enabled, audioInput == nil, let mic = AVCaptureDevice.default(for: .audio) {
            if let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input); audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
                session.addOutput(audioOutput)
            }
        } else if !enabled {
            if let ai = audioInput { session.removeInput(ai); audioInput = nil }
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
        }
    }

    // MARK: QR pairing (temporary metadata output on the running session)

    func setQRScanning(_ on: Bool) {
        sessionQueue.async { [self] in
            session.beginConfiguration()
            if on, !session.outputs.contains(metadataOutput), session.canAddOutput(metadataOutput) {
                session.addOutput(metadataOutput)
                metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
                if metadataOutput.availableMetadataObjectTypes.contains(.qr) { metadataOutput.metadataObjectTypes = [.qr] }
            } else if !on, session.outputs.contains(metadataOutput) {
                session.removeOutput(metadataOutput)
            }
            session.commitConfiguration()
        }
    }

    // MARK: Controls

    func apply(_ c: CameraControl) {
        sessionQueue.async { [self] in
            guard let d = device else { return }
            do { try d.lockForConfiguration() } catch { onError?("lock: \(error.localizedDescription)"); return }
            defer { d.unlockForConfiguration() }
            if let z = c.zoom {
                let f = CGFloat(max(Double(d.minAvailableVideoZoomFactor), min(z, Double(d.maxAvailableVideoZoomFactor))))
                d.ramp(toVideoZoomFactor: f, withRate: 8)
            }
            if let f = c.focus {
                switch f.mode {
                case .continuous:
                    if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                case .locked:
                    if let p = f.lensPosition, d.isLockingFocusWithCustomLensPositionSupported {
                        d.setFocusModeLocked(lensPosition: Float(max(0, min(1, p))))
                    } else if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                case .auto:
                    if let x = f.pointX, let y = f.pointY, d.isFocusPointOfInterestSupported {
                        d.focusPointOfInterest = devicePoint(x: x, y: y)
                    }
                    if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
                }
            }
            if let e = c.exposure {
                switch e.mode {
                case .continuous: if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                case .locked: if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                case .custom:
                    guard d.isExposureModeSupported(.custom) else { break }
                    let fmt = d.activeFormat
                    let iso = Float(e.iso ?? Double(d.iso)).clamped(fmt.minISO, fmt.maxISO)
                    let secs = (e.shutter ?? d.exposureDuration.seconds).clamped(fmt.minExposureDuration.seconds, fmt.maxExposureDuration.seconds)
                    // Shutter can't exceed the frame duration.
                    let frame = d.activeVideoMinFrameDuration.seconds
                    d.setExposureModeCustom(duration: CMTime(seconds: min(secs, frame), preferredTimescale: 1_000_000), iso: iso)
                }
            }
            if let b = c.exposureBias {
                d.setExposureTargetBias(Float(b).clamped(d.minExposureTargetBias, d.maxExposureTargetBias))
            }
            if let wb = c.whiteBalance {
                switch wb.mode {
                case .continuous:
                    if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
                case .locked:
                    if let k = wb.temperature, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                        var g = d.deviceWhiteBalanceGains(for: .init(temperature: Float(k), tint: Float(wb.tint ?? 0)))
                        let m = d.maxWhiteBalanceGain
                        g.redGain = g.redGain.clamped(1, m); g.greenGain = g.greenGain.clamped(1, m); g.blueGain = g.blueGain.clamped(1, m)
                        d.setWhiteBalanceModeLocked(with: g)
                    } else if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
                }
            }
            if let t = c.torch, d.hasTorch {
                if t <= 0.01 { d.torchMode = .off } else { try? d.setTorchModeOn(level: Float(min(t, 1))) }
            }
        }
    }

    /// Output-frame normalized point → sensor (landscape) point of interest for the current rotation.
    private func devicePoint(x: Double, y: Double) -> CGPoint {
        switch activeRotation {
        case 90: CGPoint(x: y, y: 1 - x)
        case 270: CGPoint(x: 1 - y, y: x)
        case 180: CGPoint(x: 1 - x, y: 1 - y)
        default: CGPoint(x: x, y: y)
        }
    }

    var liveValues: (iso: Double, shutter: Double, lens: Double, temperature: Double, zoom: Double)? {
        guard let d = device else { return nil }
        // temperatureAndTintValues(for:) raises an ObjC exception for gains outside [1, maxWhiteBalanceGain],
        // which the live gains briefly are during auto white balance — clamp first.
        var g = d.deviceWhiteBalanceGains
        let m = d.maxWhiteBalanceGain
        g.redGain = g.redGain.clamped(1, m); g.greenGain = g.greenGain.clamped(1, m); g.blueGain = g.blueGain.clamped(1, m)
        let tt = d.temperatureAndTintValues(for: g)
        return (Double(d.iso), d.exposureDuration.seconds, Double(d.lensPosition), Double(tt.temperature), Double(d.videoZoomFactor))
    }

    // MARK: Interruptions

    @objc private func interrupted(_ n: Notification) {
        let reason = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
        let text: String
        switch reason {
        case .videoDeviceNotAvailableInBackground: text = "Camera paused while CameraLink is in the background"
        case .audioDeviceInUseByAnotherClient: text = "Microphone in use by another app (call?)"
        case .videoDeviceInUseByAnotherClient: text = "Camera in use by another app"
        case .videoDeviceNotAvailableDueToSystemPressure: text = "Camera stopped: device too hot"
        default: text = "Camera interrupted"
        }
        onInterruption?(text)
    }

    @objc private func interruptionEnded(_ n: Notification) { onInterruption?(nil) }

    @objc private func runtimeError(_ n: Notification) {
        let err = n.userInfo?[AVCaptureSessionErrorKey] as? AVError
        onError?("Capture error: \(err?.localizedDescription ?? "unknown") — restarting")
        // Media services reset (or any runtime error): restart the session.
        sessionQueue.async { [self] in
            if let cfg = appliedConfig { _ = configure(cfg) }
            session.startRunning()
        }
    }
}

extension CaptureController: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput { videoHandler?(sampleBuffer) } else { audioHandler?(sampleBuffer) }
    }
}

extension CaptureController: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        if let s = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue { onQRCode?(s) }
    }
}

extension Comparable {
    func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
