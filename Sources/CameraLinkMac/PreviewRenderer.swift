import Foundation
import AppKit
import AVFoundation
import SwiftUI
import Observation

/// Low-latency preview: decoded frames go straight into an AVSampleBufferDisplayLayer marked
/// "display immediately" (no clock, no buffering). The layer uses aspect-fit gravity, so a 1080×1920
/// frame shows as a true portrait image — never stretched, never cropped.
@MainActor @Observable
final class PreviewRenderer {
    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    private(set) var frameSize: CGSize = .zero
    private(set) var hasVideo = false
    @ObservationIgnored nonisolated(unsafe) private var formatDesc: CMVideoFormatDescription?
    @ObservationIgnored nonisolated(unsafe) private var lastSize: CGSize = .zero
    @ObservationIgnored nonisolated(unsafe) private var mirrored = false

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    nonisolated func enqueue(_ pb: CVPixelBuffer, pts: CMTime) {
        if formatDesc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDesc!, imageBuffer: pb) {
            var d: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &d)
            formatDesc = d
        }
        guard let fd = formatDesc else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        let size = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
        if size != lastSize {
            lastSize = size
            Task { @MainActor in self.frameSize = size; self.hasVideo = true }
        } else if lastSize != .zero {
            Task { @MainActor in if !self.hasVideo { self.hasVideo = true } }
        }
    }

    func showDisconnected() {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true) { }
        hasVideo = false
    }
}

struct PreviewLayerView: NSViewRepresentable {
    let renderer: PreviewRenderer
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer = CALayer()
        v.layer?.backgroundColor = NSColor.black.cgColor
        renderer.layer.frame = v.bounds
        renderer.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(renderer.layer)
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
