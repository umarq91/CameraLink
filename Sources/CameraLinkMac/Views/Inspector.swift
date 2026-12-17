import SwiftUI
import AppKit
import CameraLinkTransport

struct Inspector: View {
    @State private var tab = Tab.camera
    enum Tab: String, CaseIterable { case camera = "Camera", format = "Format", audio = "Audio", record = "Record", script = "Script", obs = "OBS" }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch tab {
                    case .camera: CameraPanel()
                    case .format: FormatPanel()
                    case .audio: AudioPanel()
                    case .record: RecordPanel()
                    case .script: ScriptPanel()
                    case .obs: OBSPanel()
                    }
                }
                .padding(14)
            }
        }
        .background(Color(white: 0.11))
    }
}

struct PanelSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).tracking(0.6)
            content
        }
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var format: (Double) -> String = { String(format: "%.2f", $0) }
    var onCommit: (Double) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title).font(.callout); Spacer(); Text(format(value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            Slider(value: $value, in: range) { editing in if !editing { onCommit(value) } }
                .onChange(of: value) { _, v in onCommit(v) }
        }
    }
}

// MARK: Camera

struct CameraPanel: View {
    @Environment(AppModel.self) private var model
    @State private var zoom = 1.0
    @State private var bias = 0.0
    @State private var focusLocked = false
    @State private var lens = 0.5
    @State private var manualExposure = false
    @State private var iso = 100.0
    @State private var shutterDenominator = 60.0
    @State private var wbLocked = false
    @State private var kelvin = 5600.0
    @State private var torch = 0.0

    var body: some View {
        if !model.isConnected { Text("Connect an iPhone to control its camera.").foregroundStyle(.secondary).font(.callout) }
        PanelSection(title: "Camera") {
            Picker("Camera", selection: Binding(get: { model.config.cameraID ?? "" }, set: { model.config.cameraID = $0 })) {
                ForEach(model.cameras) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .disabled(model.cameras.isEmpty)
            HStack {
                Button("Front / Back") { flipCamera() }.disabled(model.cameras.count < 2)
                Spacer()
                ForEach(lensButtons, id: \.id) { cam in
                    Button(lensLabel(cam.lens)) { model.config.cameraID = cam.id }
                        .buttonStyle(.bordered).controlSize(.small)
                        .tint(model.config.cameraID == cam.id ? .accentColor : nil)
                }
            }
        }
        if let cam = model.currentCamera {
            PanelSection(title: "Zoom") {
                LabeledSlider(title: "Zoom", value: $zoom, range: cam.minZoom...min(cam.maxZoom, 15), format: { String(format: "%.1f×", $0) }) {
                    model.send(CameraControl(zoom: $0))
                }
            }
            PanelSection(title: "Exposure") {
                Toggle("Manual ISO / shutter", isOn: $manualExposure)
                    .disabled(!cam.manualExposure)
                    .onChange(of: manualExposure) { _, on in
                        model.send(CameraControl(exposure: on ? .init(mode: .custom, iso: iso, shutter: 1 / shutterDenominator) : .init(mode: .continuous)))
                    }
                if manualExposure {
                    LabeledSlider(title: "ISO", value: $iso, range: cam.minISO...cam.maxISO, format: { "\(Int($0))" }) { _ in sendExposure() }
                    LabeledSlider(title: "Shutter", value: $shutterDenominator, range: max(1 / cam.maxShutter, 2)...min(1 / cam.minShutter, 8000),
                                  format: { "1/\(Int($0))" }) { _ in sendExposure() }
                    Text("Tip: use 1/\(model.config.fps * 2) for natural motion blur (180° shutter).").font(.caption2).foregroundStyle(.secondary)
                } else {
                    LabeledSlider(title: "Exposure bias", value: $bias, range: -3...3, format: { String(format: "%+.1f EV", $0) }) {
                        model.send(CameraControl(exposureBias: $0))
                    }
                    Button("Lock exposure") { model.send(CameraControl(exposure: .init(mode: .locked))) }.controlSize(.small)
                }
                if let s = model.status, let i = s.iso, let sh = s.shutter {
                    Text("Live: ISO \(Int(i)) · 1/\(Int(1 / max(sh, 0.0001)))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            PanelSection(title: "Focus") {
                Toggle("Lock focus", isOn: $focusLocked)
                    .onChange(of: focusLocked) { _, on in
                        model.send(CameraControl(focus: on ? .init(mode: .locked, lensPosition: lens) : .init(mode: .continuous)))
                    }
                if focusLocked && cam.manualFocus {
                    LabeledSlider(title: "Focus distance", value: $lens, range: 0...1, format: { $0 < 0.05 ? "near" : ($0 > 0.95 ? "far" : String(format: "%.2f", $0)) }) {
                        model.send(CameraControl(focus: .init(mode: .locked, lensPosition: $0)))
                    }
                }
                Button("Focus on center once") { model.send(CameraControl(focus: .init(mode: .auto, pointX: 0.5, pointY: 0.4))) }.controlSize(.small)
            }
            PanelSection(title: "White balance") {
                Picker("Preset", selection: $kelvin) {
                    Text("Tungsten 3200K").tag(3200.0); Text("Fluorescent 4000K").tag(4000.0)
                    Text("Daylight 5600K").tag(5600.0); Text("Cloudy 6500K").tag(6500.0); Text("Shade 7500K").tag(7500.0)
                }
                .onChange(of: kelvin) { _, k in wbLocked = true; model.send(CameraControl(whiteBalance: .init(mode: .locked, temperature: k, tint: 0))) }
                Toggle("Lock white balance", isOn: $wbLocked)
                    .onChange(of: wbLocked) { _, on in
                        model.send(CameraControl(whiteBalance: on ? .init(mode: .locked, temperature: kelvin, tint: 0) : .init(mode: .continuous)))
                    }
            }
            PanelSection(title: "Look") {
                Toggle("Smooth skin", isOn: Binding(get: { model.smoothSkin }, set: { model.smoothSkin = $0 }))
                    .help("Very light, face-only smoothing that evens out blemishes and acne while keeping pores, eyes, brows, beard and edges sharp. Applied on the iPhone, so it's in the preview, recordings and OBS.")
                if model.smoothSkin {
                    LabeledSlider(title: "Amount", value: Binding(get: { model.smoothSkinAmount }, set: { model.smoothSkinAmount = $0 }), range: 0.2...0.8,
                                  format: { $0 < 0.45 ? "subtle" : $0 < 0.65 ? "natural" : "soft" }) { _ in model.sendLook() }
                }
            }
            if cam.hasTorch {
                PanelSection(title: "Torch") {
                    LabeledSlider(title: "Torch", value: $torch, range: 0...1, format: { $0 < 0.01 ? "off" : "\(Int($0 * 100))%" }) {
                        model.send(CameraControl(torch: $0))
                    }
                }
            }
        }
    }

    private var lensButtons: [CameraInfo] {
        guard let cur = model.currentCamera else { return [] }
        return model.cameras.filter { $0.position == cur.position && [.ultraWide, .wide, .telephoto].contains($0.lens) }
    }

    private func lensLabel(_ l: LensKind) -> String {
        switch l { case .ultraWide: "0.5×"; case .wide: "1×"; case .telephoto: "Tele"; default: "•" }
    }

    private func flipCamera() {
        guard let cur = model.currentCamera else { return }
        let target: CameraPosition = cur.position == .back ? .front : .back
        if let c = model.cameras.first(where: { $0.position == target && ($0.lens == .wide || $0.lens == .trueDepth) }) ?? model.cameras.first(where: { $0.position == target }) {
            model.config.cameraID = c.id
        }
    }

    private func sendExposure() {
        model.send(CameraControl(exposure: .init(mode: .custom, iso: iso, shutter: 1 / shutterDenominator)))
    }
}

// MARK: Format

struct FormatPanel: View {
    @Environment(AppModel.self) private var model
    @State private var customW = 1080
    @State private var customH = 1920
    @State private var ratioW: Double = 2.39
    @State private var ratioH: Double = 1
    @State private var editingCustom = false
    @State private var customError = false
    /// Remembers the orientation tab for a square canvas (which is neither).
    @State private var orientationChoice: CameraLinkCore.Canvas.Orientation?

    private var currentOrientation: CameraLinkCore.Canvas.Orientation {
        let c = model.config.canvas
        return c.width == c.height ? (orientationChoice ?? .vertical) : c.orientation
    }
    private var shapes: [CameraLinkCore.Canvas.Aspect] { currentOrientation == .vertical ? CameraLinkCore.Canvas.Aspect.vertical : CameraLinkCore.Canvas.Aspect.horizontal }
    private var shapeTag: String {
        if editingCustom { return "custom" }
        let a = model.config.canvas.aspect
        return a == .native ? "custom" : a.rawValue
    }
    private func tierSize(_ t: Int) -> IntSize {
        let p = model.shapeParts
        return CameraLinkCore.Canvas.fittedSize(ratio: p.w / p.h, tier: t)
    }

    var body: some View {
        @Bindable var model = model
        PanelSection(title: "Preset") {
            Picker("Preset", selection: Binding(get: { model.selectedPresetID }, set: { id in
                if let p = model.presets.first(where: { $0.id == id }) { model.apply(p) }
            })) {
                Text("Custom").tag(UUID?.none)
                ForEach(model.presets) { Text($0.name).tag(Optional($0.id)) }
            }
            .labelsHidden()
            HStack {
                Button("Save as preset…") { promptSavePreset() }.controlSize(.small)
                if let p = model.presets.first(where: { $0.id == model.selectedPresetID }), !p.builtIn {
                    Button("Delete", role: .destructive) { model.deletePreset(p) }.controlSize(.small)
                }
            }
        }
        PanelSection(title: "Canvas") {
            Picker("Orientation", selection: Binding(get: { orientationChoice ?? model.config.canvas.orientation },
                                                     set: { o in orientationChoice = o; model.setOrientation(o) })) {
                Label("Vertical", systemImage: "rectangle.portrait").tag(CameraLinkCore.Canvas.Orientation.vertical)
                Label("Horizontal", systemImage: "rectangle").tag(CameraLinkCore.Canvas.Orientation.horizontal)
            }
            .pickerStyle(.segmented).labelsHidden()
            Picker("Shape", selection: Binding(get: { shapeTag }, set: { tag in
                if tag == "custom" { editingCustom = true; let p = model.shapeParts; ratioW = p.w; ratioH = p.h }
                else if let a = CameraLinkCore.Canvas.Aspect(rawValue: tag) { editingCustom = false; model.setShape(a) }
            })) {
                ForEach(shapes, id: \.self) { a in Text("\(a.label)  ·  \(a.useCase)").tag(a.rawValue) }
                Divider()
                Text(model.config.canvas.aspect == .custom ? "Custom (\(model.config.canvas.ratioText))" : "Custom ratio…").tag("custom")
            }
            if editingCustom || model.config.canvas.aspect == .custom {
                HStack(spacing: 4) {
                    TextField("W", value: $ratioW, format: .number).frame(width: 54)
                    Text(":")
                    TextField("H", value: $ratioH, format: .number).frame(width: 54)
                    Button("Apply") { customError = !model.setCustomShape(w: ratioW, h: ratioH); if !customError { editingCustom = false; orientationChoice = nil } }
                        .controlSize(.small).keyboardShortcut(.defaultAction)
                    Button { swap(&ratioW, &ratioH) } label: { Image(systemName: "arrow.left.arrow.right") }
                        .controlSize(.small).help("Swap width and height")
                }
                Text(customError ? "Use a ratio between 1:5 and 5:1, e.g. 2.39 : 1 or 9 : 19.5."
                                 : "Any ratio, decimals allowed — 2.39:1 cinema, 1.85:1, 9:19.5 phone screen…")
                    .font(.caption2).foregroundStyle(customError ? .red : .secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker("Resolution", selection: Binding(get: { model.config.canvas.tier }, set: { model.setTier($0) })) {
                ForEach(CameraLinkCore.Canvas.tiers, id: \.self) { t in
                    let size = tierSize(t)
                    Text("\(t == 2160 ? "4K" : "\(t)p")  ·  \(size.width)×\(size.height)").tag(t)
                }
            }
            DisclosureGroup("Exact pixel size") {
                HStack {
                    TextField("W", value: $customW, format: .number).frame(width: 60)
                    Text("×")
                    TextField("H", value: $customH, format: .number).frame(width: 60)
                    Button("Use") {
                        let w = min(4096, max(144, customW)), h = min(4096, max(144, customH))
                        model.config.canvas = CameraLinkCore.Canvas(aspect: .custom, width: w, height: h)
                    }.controlSize(.small)
                }
            }
            .font(.callout)
            Picker("Phone mount", selection: Binding(get: { model.mount }, set: { model.config.mount = $0 })) {
                ForEach(Mount.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .help("Auto follows how the phone is held. Pin a mount for rigs where the phone lies flat or the sensor can't tell.")
            Text(canvasExplanation).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        PanelSection(title: "Capture") {
            Picker("Frame rate", selection: $model.config.fps) {
                ForEach([24, 25, 30, 50, 60], id: \.self) { f in
                    Text("\(f) fps").tag(f).disabled((model.currentCamera?.maxFPS(atHeight: model.effectiveConfig.captureHeight) ?? 60) < Double(f))
                }
            }
            Picker("Sensor mode", selection: $model.config.captureHeight) { Text("1080p").tag(1080); Text("4K").tag(2160) }
            Picker("Stabilization", selection: $model.config.stabilization) {
                ForEach(Stabilization.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            Toggle("HDR video (HEVC 10-bit)", isOn: $model.config.hdr).disabled(model.config.codec != .hevc)
        }
        PanelSection(title: "Encoding") {
            Picker("Codec", selection: $model.config.codec) { Text("HEVC (H.265)").tag(VideoCodecName.hevc); Text("H.264").tag(VideoCodecName.h264) }
            LabeledSlider(title: "Bitrate", value: Binding(get: { Double(model.config.bitrateKbps) / 1000 }, set: { model.config.bitrateKbps = Int($0 * 1000) }),
                          range: 4...100, format: { "\(Int($0)) Mb/s" }) { _ in }
            Text("The recording is this exact stream (passthrough). Over Wi-Fi, keep ≤ 30 Mb/s; USB handles 100.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        PanelSection(title: "Guides") {
            Picker("Framing guide", selection: $model.guide) {
                ForEach(FramingGuide.allCases) { g in
                    Text(g.label).tag(g).disabled(g.verticalOnly && !model.config.canvas.isPortrait)
                }
            }
            Toggle("Grid", isOn: $model.showGrid)
            Toggle("Center cross", isOn: $model.showCenter)
            Toggle("Face framing assistant", isOn: $model.showFaceGuide)
        }
    }

    var canvasExplanation: String {
        let c = model.effectiveConfig
        let sensor = c.captureHeight >= 2160 ? IntSize(width: 3840, height: 2160) : IntSize(width: 1920, height: 1080)
        let rotation = model.phoneRotation
        let rotated = CanvasGeometry.rotatedSize(sensor: sensor, rotation: rotation)
        let out = CanvasGeometry.outputSize(source: rotated, canvas: c.canvas)
        let crop = CanvasGeometry.cropRect(source: rotated, canvas: c.canvas)
        let held = Mount.isPortrait(rotation: rotation) ? "upright" : "sideways"
        var s = "Phone \(held)\(model.status?.rotation == nil ? " (expected)" : ""): sensor \(sensor.width)×\(sensor.height) → \(rotated.width)×\(rotated.height)"
        if crop.width != rotated.width || crop.height != rotated.height { s += " → crop \(crop.width)×\(crop.height)" }
        s += " → output \(out.width)×\(out.height)."
        if out.width != c.canvas.width || out.height != c.canvas.height { s += " (Clamped: no upscaling. Choose 4K sensor mode for \(c.canvas.width)×\(c.canvas.height).)" }
        if CanvasGeometry.coverage(source: rotated, canvas: c.canvas) < 0.5 {
            s += c.canvas.isPortrait ? " Hold the phone upright for full quality." : " Turn the phone sideways for full quality."
        }
        return s
    }

    private func promptSavePreset() {
        let alert = NSAlert()
        alert.messageText = "Save preset"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Preset name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty { model.saveCurrentAsPreset(named: field.stringValue) }
    }
}

// MARK: Audio

struct AudioPanel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var audio = model.audio
        PanelSection(title: "Input") {
            Picker("Source", selection: $audio.selectedID) {
                ForEach(model.audio.inputs) { Text("\($0.name) · \($0.transport)").tag($0.id) }
                Divider()
                Text("iPhone microphone").tag(AudioCapture.phoneMicID)
            }
            .labelsHidden()
            .onChange(of: model.audio.selectedID) { _, _ in model.pushConfig() }
            AudioMeter(level: model.audio.level, peak: model.audio.peakHold).frame(height: 12)
            if let e = model.audio.error { Text(e).font(.caption).foregroundStyle(.red) }
            Text(model.audio.usesPhoneMic
                 ? "Audio is captured on the iPhone and sent over the link with the video."
                 : "Audio is captured on this Mac and aligned to the iPhone video with continuous clock sync.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        PanelSection(title: "Format") {
            Picker("Sample rate", selection: $audio.sampleRate) { Text("44.1 kHz").tag(44100.0); Text("48 kHz").tag(48000.0) }
                .disabled(model.audio.usesPhoneMic)
        }
        PanelSection(title: "Monitoring") {
            Toggle("Monitor input (use headphones)", isOn: $audio.monitorEnabled).disabled(model.audio.usesPhoneMic)
            if model.audio.monitorEnabled {
                LabeledSlider(title: "Volume", value: Binding(get: { Double(model.audio.monitorVolume) }, set: { model.audio.monitorVolume = Float($0) }), range: 0...1,
                              format: { "\(Int($0 * 100))%" }) { _ in }
            }
        }
        PanelSection(title: "Sync") {
            LabeledSlider(title: "A/V offset", value: $audio.avOffsetMs, range: -500...500, format: { String(format: "%+.0f ms", $0) }) {
                model.recorder.setAudioOffset(ms: $0)
            }
            Text("Positive delays audio. Bluetooth mics usually need about −150 to −250 ms. Clock drift: \(String(format: "%.1f", model.stats.driftPPM)) ppm (corrected automatically).")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Record

struct RecordPanel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var rec = model.recorder
        @Bindable var model = model
        PanelSection(title: "Project") {
            TextField("Project name", text: $rec.project)
            Label(rec.takeFolder.path, systemImage: "folder").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                .textSelection(.enabled)
            HStack {
                Button("Choose folder…") { chooseFolder() }.controlSize(.small)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([rec.destination]) }.controlSize(.small)
            }
        }
        PanelSection(title: "File") {
            Picker("Container", selection: $rec.container) { Text("MP4 (Reels/TikTok)").tag(TakeRecorder.Container.mp4); Text("MOV (editing)").tag(TakeRecorder.Container.mov) }
            Text("Recording is always written as a crash-safe fragmented MOV; MP4 is a lossless remux on stop.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        PanelSection(title: "Start") {
            Picker("Countdown", selection: $rec.countdownSeconds) { Text("Off").tag(0); Text("3 s").tag(3); Text("5 s").tag(5); Text("10 s").tag(10) }
        }
        PanelSection(title: "Take notes") {
            TextEditor(text: $model.takeNotes).frame(height: 70).font(.callout).scrollContentBackground(.hidden).background(Color(white: 0.16))
        }
        PanelSection(title: "Backup") {
            Toggle("Also record on iPhone (backup)", isOn: $model.config.localBackup)
            Text("Writes the same encoded stream to the phone's storage, so a dropped link never loses footage.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        if p.runModal() == .OK, let u = p.url { model.recorder.destination = u }
    }
}

// MARK: OBS

struct OBSPanel: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        PanelSection(title: "Virtual camera") {
            Toggle("Send feed to “CameraLink iPhone Camera”", isOn: $model.virtualCameraEnabled)
                .onChange(of: model.virtualCameraEnabled) { _, _ in model.syncFlags() }
            Text("A clean feed (no guides or UI) at the canvas size. OBS, Zoom and QuickTime see it as a camera once the camera extension is installed.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Install virtual camera") { model.extensionInstaller.install() }.controlSize(.small)
                switch model.extensionInstaller.state {
                case .installed: Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                case .needsApproval: Text("Approve in System Settings → Login Items & Extensions → Camera Extensions").font(.caption2).foregroundStyle(.orange)
                case .working: ProgressView().controlSize(.small)
                case .failed(let e): Text(e).font(.caption2).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                case .unknown: EmptyView()
                }
            }
        }
        PanelSection(title: "OBS Studio") {
            switch model.obs.phase {
            case .connected(let v): Label("Connected · OBS \(v)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .connecting: ProgressView().controlSize(.small)
            case .failed(let e): Text(e).font(.caption).foregroundStyle(.red)
            case .disconnected: Text(model.obs.obsInstalledURL == nil ? "OBS not found in Applications." : "Not connected").foregroundStyle(.secondary)
            }
            Button("OBS setup wizard…") { model.showOBSWizard = true }
            if case .connected = model.obs.phase {
                HStack {
                    Button(model.obs.isRecording ? "Stop OBS recording" : "Start OBS recording") {
                        Task { try? await model.obs.isRecording ? model.obs.stopRecording() : model.obs.startRecording() }
                    }
                }
            }
        }
    }
}

/// Toolbar canvas menu: the common shapes for both orientations at the current resolution.
struct CanvasToolbarPicker: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Menu {
            Section("Vertical") {
                ForEach(CameraLinkCore.Canvas.Aspect.vertical, id: \.self) { a in item(a) }
            }
            Section("Horizontal") {
                ForEach(CameraLinkCore.Canvas.Aspect.horizontal.filter { $0 != .square }, id: \.self) { a in item(a) }
            }
            if model.config.canvas.aspect == .custom {
                Divider()
                Text("Custom · \(model.config.canvas.label)")
            }
            Divider()
            Text("Custom ratios: Inspector → Format").font(.caption)
        } label: {
            Label(model.config.canvas.label, systemImage: model.config.canvas.isPortrait ? "rectangle.portrait" : "rectangle")
                .labelStyle(.titleAndIcon)
        }
        .frame(width: 200)
        .help("Output canvas — what the recording and OBS receive")
    }

    private func item(_ a: CameraLinkCore.Canvas.Aspect) -> some View {
        Button {
            model.setShape(a)
        } label: {
            let on = model.config.canvas.aspect == a
            Label("\(a.label)  \(a.useCase)", systemImage: on ? "checkmark" : "")
        }
    }
}
