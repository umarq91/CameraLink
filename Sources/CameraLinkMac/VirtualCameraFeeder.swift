import Foundation
import CoreMediaIO
import CoreMedia
import CoreVideo
import CameraLinkCore

/// Pushes decoded frames into the CameraLink camera extension's *sink* stream (Apple DTS-recommended path):
/// find the device by its model UID, find its sink stream, start it, get its CMSimpleQueue via
/// `CMIOStreamCopyBufferQueue`, and `CMSimpleQueueEnqueue` sample buffers. The extension then serves them
/// from its source stream to OBS / Zoom / QuickTime as a normal camera.
final class VirtualCameraFeeder: @unchecked Sendable {
    static let deviceModelUID = "app.camlink.camera.model"
    static let deviceName = "CameraLink iPhone Camera"

    private let queue = DispatchQueue(label: "camlink.vcam")
    private var deviceID: CMIOObjectID = 0
    private var sinkStreamID: CMIOStreamID = 0
    private var bufferQueue: CMSimpleQueue?
    private(set) var isConnected = false
    private var formatDesc: CMVideoFormatDescription?
    private var lastAttempt = Date.distantPast

    init() {
        // Let this process see DAL/CMIO devices published by extensions ("screen capture devices" opt-in also
        // covers system-extension cameras on modern macOS).
        var prop = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    /// Frames are dropped silently while the extension isn't installed; we retry discovery every 3 s.
    func push(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        queue.async { [self] in
            if !isConnected {
                guard Date().timeIntervalSince(lastAttempt) > 3 else { return }
                lastAttempt = Date()
                connect()
                guard isConnected else { return }
            }
            guard let q = bufferQueue else { return }
            // Keep latency minimal: if the extension hasn't consumed, drop instead of queueing.
            if CMSimpleQueueGetCount(q) >= CMSimpleQueueGetCapacity(q) - 1 { return }
            guard let sample = makeSample(pixelBuffer, pts: pts) else { return }
            let st = CMSimpleQueueEnqueue(q, element: Unmanaged.passRetained(sample).toOpaque())
            if st != noErr { Unmanaged.passUnretained(sample).release() }
        }
    }

    func disconnect() {
        queue.async { [self] in
            if isConnected { CMIODeviceStopStream(deviceID, sinkStreamID) }
            isConnected = false; bufferQueue = nil
        }
    }

    private func makeSample(_ pb: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        if formatDesc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDesc!, imageBuffer: pb) {
            var d: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &d)
            formatDesc = d
        }
        guard let fd = formatDesc else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var s: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &s)
        return s
    }

    private func connect() {
        guard let dev = findDevice() else { return }
        guard let sink = findSinkStream(dev) else { Log.app.error("vcam: sink stream not found"); return }
        var q: Unmanaged<CMSimpleQueue>?
        let st = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &q)
        guard st == noErr, let q else { Log.app.error("vcam: CMIOStreamCopyBufferQueue \(st)"); return }
        bufferQueue = q.takeRetainedValue()
        let startSt = CMIODeviceStartStream(dev, sink)
        guard startSt == noErr else { Log.app.error("vcam: start sink \(startSt)"); bufferQueue = nil; return }
        deviceID = dev; sinkStreamID = sink; isConnected = true
        Log.app.info("vcam: connected to sink stream \(sink)")
    }

    private func address(_ selector: Int, scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector), mScope: CMIOObjectPropertyScope(scope),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private func objectIDs(_ object: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    private func string(_ object: CMIOObjectID, _ selector: Int) -> String? {
        var addr = address(selector)
        var cf: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &cf) == noErr, let cf else { return nil }
        return cf.takeRetainedValue() as String
    }

    private func findDevice() -> CMIOObjectID? {
        objectIDs(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).first {
            string($0, kCMIODevicePropertyModelUID) == Self.deviceModelUID || string($0, kCMIOObjectPropertyName) == Self.deviceName
        }
    }

    private func findSinkStream(_ device: CMIOObjectID) -> CMIOStreamID? {
        let streams = objectIDs(device, kCMIODevicePropertyStreams)
        // Direction 0 = output from the client into the device, i.e. the sink.
        for s in streams {
            var addr = address(kCMIOStreamPropertyDirection)
            var dir: UInt32 = 1
            var used: UInt32 = 0
            if CMIOObjectGetPropertyData(s, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &dir) == noErr, dir == 0 { return s }
        }
        return streams.count > 1 ? streams.last : nil
    }
}
