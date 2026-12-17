import Foundation
import CoreMediaIO
import CoreMedia
import CoreVideo
import VideoToolbox
import IOKit.audio
import os

// CameraLink virtual camera (CoreMediaIO Camera Extension, macOS 12.3+).
//
// One device with two streams:
//  - source: what OBS / Zoom / QuickTime see ("CameraLink iPhone Camera"), in the formats listed below,
//    including real portrait sizes.
//  - sink: the CameraLink app enqueues decoded iPhone frames here (CMIOStreamCopyBufferQueue on the host side).
// Frames from the sink are forwarded to the source, scaled aspect-fit (never stretched) into the format the
// client selected. With no host feed, a "waiting for iPhone" frame is shown.

private let log = Logger(subsystem: "app.camlink.camera-extension", category: "extension")
let deviceModelUID = "app.camlink.camera.model"   // must match VirtualCameraFeeder.deviceModelUID
let deviceName = "CameraLink iPhone Camera"

struct VCFormat { let width: Int32; let height: Int32 }
/// Portrait first: OBS lists these as resolution choices.
let supportedFormats: [VCFormat] = [
    .init(width: 1080, height: 1920), .init(width: 1440, height: 2560), .init(width: 1080, height: 1350),
    .init(width: 1080, height: 1080), .init(width: 1920, height: 1080), .init(width: 720, height: 1280), .init(width: 1280, height: 720),
    // Added for horizontal and other shapes (appended so existing format indices keep their meaning).
    .init(width: 2560, height: 1440), .init(width: 3840, height: 2160), .init(width: 1440, height: 1080), .init(width: 1080, height: 1440),
]
let frameRate: Int32 = 30

final class ExtensionDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: ExtensionStreamSource!
    private var sinkStream: ExtensionSinkSource!
    private var streamingCounter = 0
    private var sinkStarted = false
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "camlink.extension.timer", qos: .userInteractive)
    private var lastSinkFrame: CVPixelBuffer?
    private var lastSinkTime = Date.distantPast
    private var placeholder: CVPixelBuffer?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolSize: (Int32, Int32) = (0, 0)
    private var sequence: UInt64 = 0
    private var sinkClient: CMIOExtensionClient?

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: UUID(uuidString: "6F1E3A2B-6C1D-4F7A-9E2B-CA0000000001")!,
                                     legacyDeviceID: nil, source: self)
        let formats = supportedFormats.map { f -> CMIOExtensionStreamFormat in
            var desc: CMFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                           width: f.width, height: f.height, extensions: nil, formatDescriptionOut: &desc)
            let d = CMTime(value: 1, timescale: frameRate)
            return CMIOExtensionStreamFormat(formatDescription: desc!, maxFrameDuration: d, minFrameDuration: d, validFrameDurations: nil)
        }
        sourceStream = ExtensionStreamSource(localizedName: "CameraLink.Video", streamID: UUID(uuidString: "6F1E3A2B-6C1D-4F7A-9E2B-CA0000000002")!,
                                             formats: formats, device: device, direction: .source)
        sinkStream = ExtensionSinkSource(localizedName: "CameraLink.Sink", streamID: UUID(uuidString: "6F1E3A2B-6C1D-4F7A-9E2B-CA0000000003")!,
                                         formats: formats, device: device, owner: self)
        do {
            try device.addStream(sourceStream.stream)
            try device.addStream(sinkStream.stream)
        } catch { fatalError("addStream failed: \(error)") }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let t = transfer { VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox) }
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { p.model = deviceModelUID }
        return p
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: Source streaming

    func startStreaming() {
        queue.async { [self] in
            streamingCounter += 1
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(frameRate), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.emitFrame() }
            t.resume()
            timer = t
        }
    }

    func stopStreaming() {
        queue.async { [self] in
            streamingCounter = max(0, streamingCounter - 1)
            if streamingCounter == 0 { timer?.cancel(); timer = nil }
        }
    }

    private func emitFrame() {
        let fmt = supportedFormats[min(sourceStream.activeFormatIndex, supportedFormats.count - 1)]
        let fresh = Date().timeIntervalSince(lastSinkTime) < 1
        guard let out = (fresh ? lastSinkFrame : nil).flatMap({ fit($0, to: fmt) }) ?? placeholderFrame(fmt) else { return }
        var desc: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: out, formatDescriptionOut: &desc)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: frameRate),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: out, formatDescription: desc!, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        sequence += 1
        sourceStream.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * 1e9))
    }

    /// Aspect-fit (letterbox) into the client's format; passthrough when sizes already match.
    private func fit(_ src: CVPixelBuffer, to f: VCFormat) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(src) == Int(f.width) && CVPixelBufferGetHeight(src) == Int(f.height)
            && CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA { return src }
        guard let transfer else { return nil }
        if pool == nil || poolSize != (f.width, f.height) {
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: f.width,
                                          kCVPixelBufferHeightKey: f.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (f.width, f.height)
        }
        var dst: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        return VTPixelTransferSessionTransferImage(transfer, from: src, to: dst) == noErr ? dst : nil
    }

    private func placeholderFrame(_ f: VCFormat) -> CVPixelBuffer? {
        if let p = placeholder, CVPixelBufferGetWidth(p) == Int(f.width), CVPixelBufferGetHeight(p) == Int(f.height) { return p }
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, Int(f.width), Int(f.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            // Dark grey frame; the app shows status — the feed itself stays clean.
            memset(base, 0x18, CVPixelBufferGetBytesPerRow(pb) * Int(f.height))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        placeholder = pb
        return pb
    }

    // MARK: Sink (host app → extension)

    func startSink(client: CMIOExtensionClient) {
        sinkClient = client
        sinkStarted = true
        consumeSink()
    }

    func stopSink() { sinkStarted = false; sinkClient = nil }

    private func consumeSink() {
        guard sinkStarted, let client = sinkClient else { return }
        sinkStream.stream.consumeSampleBuffer(from: client) { [weak self] sample, seq, _, _, err in
            guard let self else { return }
            if let sample, let pb = CMSampleBufferGetImageBuffer(sample) {
                self.queue.async { self.lastSinkFrame = pb; self.lastSinkTime = Date() }
                let output = CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1e9))
                self.sinkStream.stream.notifyScheduledOutputChanged(output)
            }
            if err != nil { usleep(5_000) }
            self.consumeSink()
        }
    }
}

final class ExtensionStreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let device: CMIOExtensionDevice
    private let _formats: [CMIOExtensionStreamFormat]
    var activeFormatIndex = 0

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: CMIOExtensionDevice, direction: CMIOExtensionStream.Direction) {
        self.device = device
        _formats = formats
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: direction, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { _formats }
    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = activeFormatIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: frameRate) }
        return p
    }

    func setStreamProperties(_ p: CMIOExtensionStreamProperties) throws {
        if let i = p.activeFormatIndex, i < _formats.count { activeFormatIndex = i }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { (device.source as? ExtensionDeviceSource)?.startStreaming() }
    func stopStream() throws { (device.source as? ExtensionDeviceSource)?.stopStreaming() }
}

final class ExtensionSinkSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let _formats: [CMIOExtensionStreamFormat]
    private weak var owner: ExtensionDeviceSource?
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: CMIOExtensionDevice, owner: ExtensionDeviceSource) {
        _formats = formats
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { _formats }
    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: frameRate) }
        if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 3 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
        return p
    }

    func setStreamProperties(_ p: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else { throw NSError(domain: "camlink", code: 1) }
        owner?.startSink(client: client)
    }

    func stopStream() throws { owner?.stopSink() }
}

final class ExtensionProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: ExtensionDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = ExtensionDeviceSource(localizedName: deviceName)
        do { try provider.addDevice(deviceSource.device) } catch { fatalError("addDevice: \(error)") }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "CameraLink" }
        return p
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}
