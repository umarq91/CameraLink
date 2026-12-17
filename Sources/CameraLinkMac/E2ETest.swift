import Foundation
import AppKit
import CameraLinkTransport

/// Automated end-to-end run used by scripts/e2e-test.sh — drives the real app (connection, clock sync,
/// decode, preview, passthrough recording, MP4 remux) against the `camlink-sim` sender, then writes a JSON
/// report and quits. Launch: CameraLink --e2e-test SECONDS --e2e-out PATH [--e2e-canvas 9:16|16:9|W:H|1440] [--e2e-tier 1080]
/// [--e2e-mount auto|upright|sideways] [--e2e-phone-audio]
@MainActor
enum E2ETest {
    static func runIfRequested(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--e2e-test"), i + 1 < args.count, let seconds = Double(args[i + 1]) else { return }
        let out = args.firstIndex(of: "--e2e-out").map { URL(fileURLWithPath: args[$0 + 1]) }
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("camlink-e2e.json")
        let canvasArg = args.firstIndex(of: "--e2e-canvas").map { args[$0 + 1] } ?? "9:16"
        let phoneAudio = args.contains("--e2e-phone-audio")
        let tier = args.firstIndex(of: "--e2e-tier").flatMap { Int(args[$0 + 1]) } ?? 1080
        let mountArg = args.firstIndex(of: "--e2e-mount").flatMap { Mount(rawValue: args[$0 + 1]) } ?? .auto
        let dest = args.firstIndex(of: "--e2e-dest").map { URL(fileURLWithPath: args[$0 + 1]) }

        Task {
            var report: [String: Any] = ["seconds": seconds, "canvas": canvasArg]
            func finish(_ ok: Bool, _ msg: String) {
                report["ok"] = ok; report["message"] = msg
                if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: out) }
                NSApp.terminate(nil)
            }
            if let dest { model.recorder.persistDestination = false; model.recorder.destination = dest }
            model.recorder.persistDestination = false
            model.recorder.project = "E2E"
            let savedCountdown = model.recorder.countdownSeconds
            model.recorder.countdownSeconds = 0
            defer { model.recorder.countdownSeconds = savedCountdown }
            if canvasArg == "1440" {
                model.config.canvas = .portrait1440
            } else {
                let p = canvasArg.split(separator: ":").compactMap { Double($0) }
                guard p.count == 2, let c = Canvas.custom(w: p[0], h: p[1], tier: tier) else { finish(false, "bad --e2e-canvas \(canvasArg)"); return }
                model.config.canvas = c
            }
            model.config.mount = mountArg
            model.config.captureHeight = model.config.canvas.requiredCaptureHeight
            report["canvasSize"] = "\(model.config.canvas.width)x\(model.config.canvas.height)"
            report["mount"] = mountArg.rawValue
            if phoneAudio { model.audio.selectedID = AudioCapture.phoneMicID }
            model.connection.connect(to: model.connection.directDevice)

            // Wait for video at the size the phone says it should be sending for how it's held.
            let target = model.config.canvas
            @MainActor func expected() -> IntSize? {
                guard let rot = model.status?.rotation else { return nil }
                return CanvasGeometry.outputSize(source: CanvasGeometry.rotatedSize(sensor: model.sensorSize, rotation: rot), canvas: target)
            }
            var waited = 0.0
            while !(model.preview.hasVideo && expected().map { $0.width == model.stats.width && $0.height == model.stats.height } == true) {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
                if waited > 15 { finish(false, "no video within 15 s (phase \(model.connection.phase), stats \(model.stats))"); return }
            }
            report["timeToVideo"] = waited
            report["rotationAtStart"] = model.status?.rotation ?? -1
            report["orientationWarning"] = model.orientationWarning ?? NSNull()
            try? await Task.sleep(nanoseconds: 1_000_000_000)   // let clock sync settle
            model.startRecording()
            // Sample the stream size while recording: it must never change mid-take, even if the phone turns.
            var sizes = Set<String>()
            let sampler = Task { @MainActor in
                while !Task.isCancelled {
                    if model.recorder.state == .recording { sizes.insert("\(model.stats.width)x\(model.stats.height)") }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(seconds / 2 * 1e9))
            model.togglePause()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            model.togglePause()
            try? await Task.sleep(nanoseconds: UInt64(seconds / 2 * 1e9))
            sampler.cancel()
            report["sizesDuringTake"] = sizes.sorted()
            report["deviceRotationAtStop"] = model.status?.deviceRotation ?? -1
            report["statsAtStop"] = [
                "fps": model.stats.fps, "kbps": model.stats.kbps, "rttMs": model.stats.rttMs, "latencyMs": model.stats.latencyMs,
                "dropped": model.stats.droppedFrames, "width": model.stats.width, "height": model.stats.height,
            ] as [String: Any]
            report["phoneStatusReceived"] = model.status != nil
            report["cameras"] = model.cameras.map(\.name)
            await model.recorder.stop()
            model.recorder.refreshTakes()
            if let take = model.recorder.takes.first, let url = model.recorder.url(for: take) {
                report["file"] = url.path
                report["take"] = take.name
                report["files"] = take.files
            }
            report["recorderError"] = model.recorder.lastError ?? NSNull()
            // After the take the phone is free to follow how it's held again: give it a few seconds.
            let before = model.status?.rotation
            for _ in 0..<40 where model.status?.rotation == before { try? await Task.sleep(nanoseconds: 100_000_000) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            report["rotationAfterTake"] = model.status?.rotation ?? -1
            report["sizeAfterTake"] = "\(model.stats.width)x\(model.stats.height)"
            finish(model.recorder.lastError == nil && report["file"] != nil, "done")
        }
    }
}
