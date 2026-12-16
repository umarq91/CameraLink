import Foundation
import AppKit
import CameraLinkTransport

/// Automated end-to-end run used by scripts/e2e-test.sh — drives the real app (connection, clock sync,
/// decode, preview, passthrough recording, MP4 remux) against the `camlink-sim` sender, then writes a JSON
/// report and quits. Launch: CameraLink --e2e-test SECONDS --e2e-out PATH [--e2e-canvas 9:16|4:5|16:9] [--e2e-phone-audio]
@MainActor
enum E2ETest {
    static func runIfRequested(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--e2e-test"), i + 1 < args.count, let seconds = Double(args[i + 1]) else { return }
        let out = args.firstIndex(of: "--e2e-out").map { URL(fileURLWithPath: args[$0 + 1]) }
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("camlink-e2e.json")
        let canvasArg = args.firstIndex(of: "--e2e-canvas").map { args[$0 + 1] } ?? "9:16"
        let phoneAudio = args.contains("--e2e-phone-audio")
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
            switch canvasArg {
            case "4:5": model.config.canvas = .feed4x5
            case "16:9": model.config.canvas = .landscape1080
            case "1440": model.config.canvas = .portrait1440
            default: model.config.canvas = .portrait1080
            }
            model.config.captureHeight = canvasArg == "1440" ? 2160 : 1080
            if phoneAudio { model.audio.selectedID = AudioCapture.phoneMicID }
            model.connection.connect(to: model.connection.directDevice)

            // Wait for video at the requested size.
            let target = model.config.canvas
            var waited = 0.0
            while !(model.preview.hasVideo && model.stats.width == CanvasGeometry.outputSize(
                source: CanvasGeometry.rotatedSize(sensor: target.requiredCaptureHeight == 2160 ? IntSize(width: 3840, height: 2160) : IntSize(width: 1920, height: 1080), rotation: target.rotation),
                canvas: target).width) {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 0.1
                if waited > 15 { finish(false, "no video within 15 s (phase \(model.connection.phase), stats \(model.stats))"); return }
            }
            report["timeToVideo"] = waited
            try? await Task.sleep(nanoseconds: 1_000_000_000)   // let clock sync settle
            model.startRecording()
            try? await Task.sleep(nanoseconds: UInt64(seconds / 2 * 1e9))
            model.togglePause()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            model.togglePause()
            try? await Task.sleep(nanoseconds: UInt64(seconds / 2 * 1e9))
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
            finish(model.recorder.lastError == nil && report["file"] != nil, "done")
        }
    }
}
