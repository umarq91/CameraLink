import Foundation
import Testing
@testable import CameraLinkCore

@Suite struct WireTests {
    let samples: [WireMessage] = [
        .control(.hello(Hello(deviceName: "Test", model: "iPhone16,1", systemVersion: "18.2", cameras: [
            CameraInfo(id: "c1", name: "Back Wide", position: .back, lens: .wide,
                       formats: [.init(width: 3840, height: 2160, maxFPS: 60, hdr: true)],
                       minZoom: 1, maxZoom: 10, hasTorch: true, manualFocus: true, manualExposure: true,
                       minISO: 32, maxISO: 3072, minShutter: 0.0001, maxShutter: 0.5)]))),
        .control(.config(StreamConfig(cameraID: "c1", canvas: .feed4x5))),
        .control(.control(CameraControl(zoom: 2, focus: .init(mode: .locked, lensPosition: 0.5)))),
        .control(.requestKeyframe),
        .control(.backup(start: true)),
        .videoFormat(.init(stream: 0, codec: .hevc, width: 1080, height: 1920, parameterSets: [Data([1, 2, 3]), Data([4]), Data()])),
        .videoFrame(.init(stream: 0, isKeyframe: true, ptsNanos: -123_456_789_000, durationNanos: 33_333_333, data: Data(repeating: 7, count: 5000))),
        .audioFormat(.init(sampleRate: 48000, channels: 1)),
        .audioPCM(.init(ptsNanos: 42, samples: Data([0, 1, 2, 3]))),
        .ping(seq: 9, t0: 1_000_000),
        .pong(seq: 9, t0: 1_000_000, t1: Int64.max),
    ]

    @Test func roundTripEveryMessage() throws {
        for m in samples {
            let encoded = try Wire.encode(m)
            var d = WireStreamDecoder()
            d.append(encoded)
            #expect(try d.next() == m)
            #expect(try d.next() == nil)
        }
    }

    @Test func decodesAcrossArbitraryChunkBoundaries() throws {
        var all = Data()
        for m in samples { all.append(try Wire.encode(m)) }
        var d = WireStreamDecoder()
        var out: [WireMessage] = []
        var i = 0
        var chunk = 1
        while i < all.count {
            let end = min(all.count, i + chunk)
            d.append(all.subdata(in: i..<end))
            while let m = try d.next() { out.append(m) }
            i = end
            chunk = chunk * 3 % 997 + 1   // varied chunk sizes, including 1-byte
        }
        #expect(out == samples)
    }

    @Test func skipsUnknownTypesAndRejectsOversize() throws {
        var d = WireStreamDecoder()
        d.append(Data([0, 0, 0, 2, 0x7F, 0xAA]))          // unknown type 0x7F
        d.append(try Wire.encode(.ping(seq: 1, t0: 2)))
        #expect(try d.next() == .ping(seq: 1, t0: 2))

        var bad = WireStreamDecoder()
        bad.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
        #expect(throws: WireError.self) { _ = try bad.next() }
    }

    @Test func unknownControlTypeDecodesAsUnknown() throws {
        let json = #"{"type":"teleprompter","text":"hi"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(ControlMessage.self, from: json) == .unknown("teleprompter"))
    }
}

@Suite struct CanvasTests {
    let sensor1080 = IntSize(width: 1920, height: 1080)
    let sensor4K = IntSize(width: 3840, height: 2160)

    @Test func portraitRotationSwapsDimensions() {
        #expect(CanvasGeometry.rotatedSize(sensor: sensor1080, rotation: 90) == IntSize(width: 1080, height: 1920))
        #expect(CanvasGeometry.rotatedSize(sensor: sensor1080, rotation: 270) == IntSize(width: 1080, height: 1920))
        #expect(CanvasGeometry.rotatedSize(sensor: sensor1080, rotation: 0) == sensor1080)
    }

    @Test func nineBySixteenFrom1080IsPassthrough() {
        let src = CanvasGeometry.rotatedSize(sensor: sensor1080, rotation: 90)
        #expect(CanvasGeometry.isPassthrough(source: src, canvas: .portrait1080))
    }

    @Test func fourByFiveCropsHeightOnlyAndKeepsAspect() {
        let src = IntSize(width: 1080, height: 1920)
        let crop = CanvasGeometry.cropRect(source: src, canvas: .feed4x5)
        #expect(crop == IntRect(x: 0, y: 284, width: 1080, height: 1350))
        #expect(CanvasGeometry.outputSize(source: src, canvas: .feed4x5) == IntSize(width: 1080, height: 1350))
    }

    @Test func squareFromPortrait() {
        let crop = CanvasGeometry.cropRect(source: IntSize(width: 1080, height: 1920), canvas: .square1080)
        #expect(crop.width == 1080 && crop.height == 1080 && crop.y == 420)
    }

    @Test func neverUpscales() {
        // 1440x2560 requested but only a 1080p sensor mode → clamp to 1080x1920 (same aspect).
        let src = IntSize(width: 1080, height: 1920)
        #expect(CanvasGeometry.outputSize(source: src, canvas: .portrait1440) == IntSize(width: 1080, height: 1920))
        // From 4K portrait it scales down to the exact canvas.
        let src4k = CanvasGeometry.rotatedSize(sensor: sensor4K, rotation: 90)
        #expect(CanvasGeometry.outputSize(source: src4k, canvas: .portrait1440) == IntSize(width: 1440, height: 2560))
        #expect(Canvas.portrait1440.requiredCaptureHeight == 2160)
        #expect(Canvas.portrait1080.requiredCaptureHeight == 1080)
    }

    @Test func landscapeCanvasUsesNoRotation() {
        #expect(Canvas.landscape1080.rotation == 0)
        #expect(Canvas.portrait1080.rotation == 90)
    }
}

@Suite struct ClockSyncTests {
    /// Simulates a remote clock with a fixed offset plus drift, and jittery asymmetric network delay.
    @Test func tracksOffsetAndDriftUnderJitter() {
        var est = ClockSyncEstimator()
        // Seeded, so the test is repeatable: with unseeded jitter an unlucky run could cross the 3 ms bound by chance.
        var rng = SplitMix64(seed: 0xC0FFEE)
        let trueOffset: Int64 = 5_000_000_000_123  // remote is ~5000 s ahead
        let driftPPM = 40.0
        func remote(_ local: Int64) -> Int64 { local + trueOffset + Int64(Double(local) * driftPPM / 1e6) }

        var local: Int64 = 0
        for _ in 0..<120 {   // two minutes of 1 Hz pings
            let up = Int64.random(in: 500_000...8_000_000, using: &rng)      // 0.5–8 ms
            let down = Int64.random(in: 500_000...8_000_000, using: &rng)
            let t0 = local
            let t1 = remote(local + up)
            let t3 = local + up + down
            est.add(t0: t0, t1: t1, t3: t3)
            local += 1_000_000_000
        }
        #expect(est.isSynced)
        let errNow = abs(est.offset(atLocal: local) - (remote(local) - local))
        #expect(errNow < 3_000_000, "offset error \(errNow) ns")   // < 3 ms
        #expect(abs(est.driftPPM - driftPPM) < 15, "drift \(est.driftPPM) ppm")

        // Mapping a remote timestamp back to local is consistent.
        let r = remote(local)
        #expect(abs(est.toLocal(remote: r) - local) < 3_000_000)
    }

    /// What A/V sync depends on is the offset, not the drift figure (which is noisy with a 64-sample window).
    /// Over ten minutes of 1 Hz pings with 40 ppm drift and 0.5–8 ms random one-way delays, the offset error
    /// must stay under 3 ms for every one of 50 different random runs (measured worst case: ~1.8 ms).
    @Test func offsetStaysAccurateOverTenMinutesForManyRandomRuns() {
        for seed in 1...50 {
            var rng = SplitMix64(seed: UInt64(seed))
            var est = ClockSyncEstimator()
            let trueOffset: Int64 = -3_000_000_000_777
            func remote(_ l: Int64) -> Int64 { l + trueOffset + Int64(Double(l) * 40 / 1e6) }
            var local: Int64 = 0
            var worst: Int64 = 0
            for i in 0..<600 {
                let up = Int64.random(in: 500_000...8_000_000, using: &rng)
                let down = Int64.random(in: 500_000...8_000_000, using: &rng)
                est.add(t0: local, t1: remote(local + up), t3: local + up + down)
                local += 1_000_000_000
                if i >= 30 { worst = max(worst, abs(est.offset(atLocal: local) - (remote(local) - local))) }
            }
            #expect(worst < 3_000_000, "seed \(seed): worst offset error \(worst) ns")
        }
    }

    @Test func singleSampleGivesMidpointOffset() {
        var est = ClockSyncEstimator()
        est.add(t0: 1000, t1: 10_500, t3: 2000)
        #expect(est.offset(atLocal: 1500) == 9000)
    }
}

@Suite struct PairingTests {
    @Test func urlRoundTrip() throws {
        let rec = PairingRecord.generate(macID: "ABC-123", macName: "Omer’s MacBook Pro")
        let parsed = try #require(PairingRecord(url: rec.url))
        #expect(parsed == rec)
        #expect(PairingRecord(url: URL(string: "camlink://pair?id=x&key=short")!) == nil)
    }
}

@Suite struct PrompterTests {
    @Test func wordCountAndDuration() {
        let p = PrompterState(text: "one two  three\nfour\tfive ", wordsPerMinute: 150)
        #expect(p.wordCount == 5)
        #expect(abs(p.duration - 2.0) < 1e-9)
    }

    @Test func progressAdvancesOnlyWhilePlaying() {
        var p = PrompterState(text: Array(repeating: "word", count: 120).joined(separator: " "), playing: false, progress: 0.25, wordsPerMinute: 120)
        #expect(p.progress(after: 10) == 0.25)
        p.playing = true
        #expect(abs(p.progress(after: 30) - 0.75) < 1e-9)   // 60 s script, 30 s → +0.5
        #expect(p.progress(after: 1000) == 1)
    }

    @Test func roundTripsOverTheWire() throws {
        let p = PrompterState(text: "Hello — world ✨", showOnPhone: true, playing: true, progress: 0.4, wordsPerMinute: 170, phoneFontSize: 34, mirrored: true)
        let data = try JSONEncoder().encode(ControlMessage.prompter(p))
        #expect(try JSONDecoder().decode(ControlMessage.self, from: data) == .prompter(p))
    }

    @Test func phoneCommandsRoundTripAndUnknownIsIgnored() throws {
        for cmd in [PrompterCommand.show, .hide, .toggle, .restart, .back, .forward, .slower, .faster] {
            let data = try JSONEncoder().encode(ControlMessage.prompterCommand(cmd))
            #expect(try JSONDecoder().decode(ControlMessage.self, from: data) == .prompterCommand(cmd))
        }
        let future = Data(#"{"type":"prompterCommand","command":"teleport"}"#.utf8)
        #expect(try JSONDecoder().decode(ControlMessage.self, from: future) == .unknown("prompterCommand"))
    }

    @Test func withheldStateCarriesOnlyAvailability() throws {
        // What the Mac sends while "Show on iPhone" is off: no text, just the flag.
        var s = PrompterState(text: "")
        s.scriptAvailable = true
        let decoded = try JSONDecoder().decode(ControlMessage.self, from: JSONEncoder().encode(ControlMessage.prompter(s)))
        guard case .prompter(let p) = decoded else { Issue.record("wrong type"); return }
        #expect(p.text.isEmpty && p.scriptAvailable == true && !p.showOnPhone)
        // Older senders omit the field.
        let old = Data(#"{"type":"prompter","prompter":{"text":"","showOnPhone":false,"playing":false,"progress":0,"wordsPerMinute":140,"phoneFontSize":30,"mirrored":false}}"#.utf8)
        guard case .prompter(let o) = try JSONDecoder().decode(ControlMessage.self, from: old) else { Issue.record("wrong type"); return }
        #expect(o.scriptAvailable == nil)
    }

    @Test func usbPairingAndPhoneScriptRoundTrip() throws {
        let rec = PairingRecord.generate(macID: "m1", macName: "Studio Mac")
        for m in [ControlMessage.pairOverUSB(rec), .prompterText("Line one\nLine two ✨"), .prompterCommand(.textLarger), .prompterCommand(.reset), .prompterCommand(.toEnd), .prompterSeek(0.42)] {
            #expect(try JSONDecoder().decode(ControlMessage.self, from: JSONEncoder().encode(m)) == m)
        }
    }
}

@Suite struct OrientationAndRatioTests {
    @Test func namedShapesFitTheirTier() {
        func size(_ a: Canvas.Aspect, _ t: Int) -> String { let c = Canvas.make(a, tier: t); return "\(c.width)x\(c.height)" }
        #expect(size(.portrait9x16, 1080) == "1080x1920")
        #expect(size(.landscape16x9, 1080) == "1920x1080")
        #expect(size(.landscape16x9, 2160) == "3840x2160")
        #expect(size(.landscape4x3, 1080) == "1440x1080")
        #expect(size(.cinema21x9, 1080) == "1920x822")
        #expect(size(.portrait4x5, 1080) == "1080x1350")
        #expect(size(.square, 1440) == "1440x1440")
        #expect(size(.landscape191, 1080) == "1920x1006")
        #expect(Canvas.make(.landscape4x3, tier: 1080).tier == 1080)
        #expect(Canvas.make(.portrait9x16, tier: 2160).tier == 2160)
    }

    @Test func customRatios() throws {
        let c = try #require(Canvas.custom(w: 2.39, h: 1, tier: 1080))
        #expect(c.aspect == .custom && c.width == 1920 && c.height == 804 && c.ratioText == "2.39:1")
        #expect(c.orientation == .horizontal && c.rotation == 0)
        let v = try #require(Canvas.custom(w: 9, h: 19.5, tier: 1080))  // modern phone screen shape, vertical
        #expect(v.orientation == .vertical && v.height == 1920 && v.width == 886)
        // Typing a known shape snaps to it.
        #expect(Canvas.custom(w: 16, h: 9, tier: 1080)?.aspect == .landscape16x9)
        #expect(Canvas.custom(w: 0, h: 9, tier: 1080) == nil)
        #expect(Canvas.custom(w: 9, h: 100, tier: 1080) == nil)
    }

    @Test func horizontalFromSidewaysPhoneIsFullQualityButFromUprightIsCropped() {
        let sensor = IntSize(width: 1920, height: 1080)
        let c = Canvas.make(.landscape16x9, tier: 1080)
        let sideways = CanvasGeometry.rotatedSize(sensor: sensor, rotation: Mount.auto.rotation(deviceAngle: 0, canvas: c))
        #expect(CanvasGeometry.isPassthrough(source: sideways, canvas: c))
        let upright = CanvasGeometry.rotatedSize(sensor: sensor, rotation: 90)
        #expect(CanvasGeometry.outputSize(source: upright, canvas: c) == IntSize(width: 1080, height: 606))
        #expect(CanvasGeometry.coverage(source: upright, canvas: c) < 0.35)
        // 21:9 from a sideways phone: a clean centred crop, never stretched.
        let wide = Canvas.make(.cinema21x9, tier: 1080)
        #expect(CanvasGeometry.cropRect(source: sideways, canvas: wide) == IntRect(x: 0, y: 128, width: 1920, height: 822))
    }

    @Test func mountResolution() {
        let v = Canvas.portrait1080, h = Canvas.make(.landscape16x9, tier: 1080)
        #expect(Mount.auto.rotation(deviceAngle: nil, canvas: v) == 90)
        #expect(Mount.auto.rotation(deviceAngle: nil, canvas: h) == 0)
        #expect(Mount.auto.rotation(deviceAngle: 178, canvas: v) == 180)
        #expect(Mount.auto.rotation(deviceAngle: -90, canvas: v) == 270)
        #expect(Mount.upright.rotation(deviceAngle: 0, canvas: h) == 90)
        #expect(Mount.sidewaysFlipped.rotation(deviceAngle: 90, canvas: v) == 180)
    }

    @Test func takeHoldsOrientationButFixedMountsStillApply() {
        var cfg = StreamConfig(canvas: Canvas.make(.landscape16x9, tier: 1080), mount: .auto)
        #expect(cfg.resolvedRotation(deviceAngle: 0) == 0)
        // The phone turns upright mid-take: the take keeps 0°; after it, the phone follows.
        #expect(cfg.resolvedRotation(deviceAngle: 90, heldRotation: 0) == 0)
        #expect(cfg.resolvedRotation(deviceAngle: 90) == 90)
        cfg.mount = .sideways
        #expect(cfg.resolvedRotation(deviceAngle: 90, heldRotation: 90) == 0)
        cfg.mount = nil   // older Mac: the canvas rotation, as before
        cfg.canvas.rotation = 180
        #expect(cfg.resolvedRotation(deviceAngle: 90) == 180)
    }

    @Test func wireCompatibility() throws {
        // New fields round-trip…
        var cfg = StreamConfig(canvas: try #require(Canvas.custom(w: 2.39, h: 1, tier: 1080)), mount: .sideways)
        cfg.fps = 25
        for m in [ControlMessage.config(cfg), .recording(true), .recording(false)] {
            #expect(try JSONDecoder().decode(ControlMessage.self, from: JSONEncoder().encode(m)) == m)
        }
        // …an older Mac's config (no mount, no ratioLabel) still decodes…
        let old = #"{"type":"config","config":{"captureHeight":1080,"fps":30,"canvas":{"aspect":"9:16","width":1080,"height":1920,"rotation":90},"codec":"hevc","bitrateKbps":20000,"stabilization":"standard","hdr":false,"phoneAudio":false,"localBackup":false}}"#
        guard case .config(let c) = try JSONDecoder().decode(ControlMessage.self, from: Data(old.utf8)) else { Issue.record("not config"); return }
        #expect(c.mount == nil && c.canvas.rotation == 90)
        // …and a shape from a newer build becomes custom instead of failing the whole message.
        let newer = old.replacingOccurrences(of: #""aspect":"9:16""#, with: #""aspect":"65:24""#)
        guard case .config(let n) = try JSONDecoder().decode(ControlMessage.self, from: Data(newer.utf8)) else { Issue.record("not config"); return }
        #expect(n.canvas.aspect == .custom && n.canvas.width == 1080)
    }
}

/// Tiny deterministic random generator for tests (SplitMix64).
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
