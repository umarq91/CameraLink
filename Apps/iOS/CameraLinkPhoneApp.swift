import SwiftUI
import AVFoundation
import CameraLinkTransport

@main
struct CameraLinkPhoneApp: App {
    @State private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
                .onAppear { model.start() }
                // camlink://pair?... from the system Camera app's QR scanner also works.
                .onOpenURL { model.handlePairURL($0) }
        }
        .onChange(of: phase) { _, p in
            // The camera can't run in the background (iOS rule); keep the screen awake while in front.
            UIApplication.shared.isIdleTimerDisabled = (p == .active)
            if p == .active { model.didBecomeActive() }
        }
    }
}

struct PhoneRootView: View {
    @Environment(PhoneModel.self) private var model

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.cameraAuthorized {
                CameraPreview(session: model.capture.session)
                    .ignoresSafeArea()
                    .opacity(model.screenDimmed ? 0 : 1)
            } else {
                PermissionCard()
            }
            if let p = model.prompter, !model.screenDimmed {
                PrompterBand(state: p, anchor: model.prompterAnchor).transition(.move(edge: .top).combined(with: .opacity))
            }
            if model.screenDimmed {
                // Black screen saves power and heat on OLED while capture keeps running.
                VStack(spacing: 10) {
                    LinkBadge()
                    Text("Screen off · tap to wake").font(.caption).foregroundStyle(.secondary)
                }
                .transition(.opacity)
            } else if model.showControls {
                GeometryReader { g in
                    // Keep status chips clear of the teleprompter band when it's showing.
                    Overlay().padding(.top, model.prompter != nil ? max(0, (g.size.height + g.safeAreaInsets.top) * model.prompterHeight - g.safeAreaInsets.top + 92) : 0)
                }
                .transition(.opacity)
            }
            if model.scanning { ScanOverlay().transition(.opacity) }
        }
        .animation(.easeInOut(duration: 0.2), value: model.showControls)
        .animation(.easeInOut(duration: 0.25), value: model.screenDimmed)
        .animation(.easeInOut(duration: 0.2), value: model.scanning)
        .animation(.easeInOut(duration: 0.3), value: model.prompter == nil)
        .sheet(isPresented: Binding(get: { model.showScriptEditor }, set: { model.showScriptEditor = $0 })) {
            ScriptEditor(initial: model.scriptForEditing)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if model.screenDimmed { model.screenDimmed = false } else { model.showControls.toggle() }
        }
    }
}

// MARK: - Shared pieces

/// Dark translucent capsule used for every on-screen chip, so the overlay reads as one system.
struct Chip<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 6) { content }
            .font(.caption.weight(.semibold).monospacedDigit())
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
            .environment(\.colorScheme, .dark)
    }
}

struct LinkBadge: View {
    @Environment(PhoneModel.self) private var model
    @State private var pulse = false
    var body: some View {
        Chip {
            switch model.link {
            case .waiting:
                Circle().fill(.orange).frame(width: 7, height: 7)
                    .opacity(pulse ? 0.35 : 1)
                    .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever()) { pulse = true } }
                Text("Waiting for Mac")
            case .connected(let kind, let name):
                Circle().fill(.green).frame(width: 7, height: 7)
                Image(systemName: kind == .usb ? "cable.connector" : "wifi")
                Text(name.map { "Live · \($0)" } ?? "Live · \(kind == .usb ? "USB" : "Wi-Fi")").lineLimit(1)
            }
        }
    }
}

struct DeviceStatusChip: View {
    @Environment(PhoneModel.self) private var model
    var body: some View {
        // iOS reports -1 (shown as 0) when the level is unknown, e.g. in the Simulator.
        if model.battery > 0 || model.charging || model.thermal == .serious || model.thermal == .critical { chip }
    }
    private var chip: some View {
        Chip {
            if model.thermal == .serious || model.thermal == .critical {
                Image(systemName: "thermometer.high").foregroundStyle(model.thermal == .critical ? .red : .orange)
            }
            Image(systemName: batteryIcon).foregroundStyle(model.battery < 0.15 && !model.charging ? .red : .primary)
            Text("\(Int((model.battery * 100).rounded()))%")
        }
    }
    private var batteryIcon: String {
        if model.charging { return "battery.100.bolt" }
        switch model.battery {
        case ..<0.15: return "battery.0"
        case ..<0.4: return "battery.25"
        case ..<0.65: return "battery.50"
        case ..<0.9: return "battery.75"
        default: return "battery.100"
        }
    }
}

struct Banner: View {
    var text: String
    var icon: String
    var color: Color
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(color.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal)
    }
}

struct RoundIconButton: View {
    var icon: String
    var label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 19, weight: .medium))
                    .frame(width: 52, height: 52)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.14)))
                Text(label).font(.caption2.weight(.medium)).foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel(label)
    }
}

// MARK: - Teleprompter

/// Script text in the top part of the screen, right under the front camera, so the eyes stay near the lens.
/// Shown only when the Mac turns on "Show on iPhone"; scrolls locally from the last state the Mac sent.
struct PrompterBand: View {
    @Environment(PhoneModel.self) private var model
    let state: PrompterState
    let anchor: Date
    @State private var dragStart: Double?
    /// While the finger moves the text: the position it shows (held until the Mac's reply arrives).
    @State private var scrubProgress: Double?
    @State private var scrubStart: Double?
    @State private var lastSeekSent = Date.distantPast
    @State private var textHeight: CGFloat = 1

    var body: some View {
        GeometryReader { g in
            let full = g.size.height + g.safeAreaInsets.top
            // Sideways, the front camera is at one end of the screen: keep the script in the half next to it,
            // so the eyes stay near the lens (and the rest of the preview stays visible).
            let landscape = g.size.width > g.size.height
            let lensOnLeft = PhoneScreen.lensOnLeft
            HStack(spacing: 0) {
            if landscape && !lensOnLeft { Spacer(minLength: 0) }
            VStack(spacing: 0) {
                // The script; the controls get their own strip below so they never cover the reading line.
                TimelineView(.animation(paused: !state.playing || scrubProgress != nil)) { ctx in
                    PhoneScrollingText(text: state.text,
                                       progress: scrubProgress ?? state.progress(after: ctx.date.timeIntervalSince(anchor)),
                                       fontSize: state.phoneFontSize,
                                       textHeight: $textHeight)
                }
                .scaleEffect(x: state.mirrored ? -1 : 1)
                .frame(height: full * model.prompterHeight)
                .background(.black.opacity(0.85))
                // Tap the text to play/pause; drag it up/down to scroll (it follows your finger).
                .contentShape(Rectangle())
                .onTapGesture { model.prompterCommand(.toggle) }
                .gesture(DragGesture(minimumDistance: 6)
                    .onChanged { v in
                        let start = scrubStart ?? state.progress(after: Date().timeIntervalSince(anchor))
                        scrubStart = start
                        let span = max(1, Double(textHeight) - state.phoneFontSize * 1.2)
                        let p = min(1, max(0, start - Double(v.translation.height) / span))
                        scrubProgress = p
                        // Keep the Mac roughly in step while dragging, without flooding the link.
                        if Date().timeIntervalSince(lastSeekSent) > 0.12 { model.prompterSeek(p); lastSeekSent = Date() }
                    }
                    .onEnded { _ in
                        if let p = scrubProgress { model.prompterSeek(p) }
                        scrubStart = nil
                    })
                .onChange(of: anchor) { if scrubStart == nil { scrubProgress = nil } }
                PrompterControls(state: state)
                    .frame(maxWidth: .infinity)
                    .background(.black.opacity(0.85))
                ResizeHandle()
                    // Global coordinates: the handle itself moves while dragging, so local ones would lag behind the finger.
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { v in
                            let start = dragStart ?? model.prompterHeight
                            dragStart = start
                            let r = PhoneModel.prompterHeightRange
                            model.prompterHeight = min(r.upperBound, max(r.lowerBound, start + v.translation.height / full))
                        }
                        .onEnded { _ in dragStart = nil })
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(duration: 0.3)) {
                            model.prompterHeight = model.prompterHeight < 0.6 ? PhoneModel.prompterHeightRange.upperBound : 0.36
                        }
                    }
                Spacer(minLength: 0)
            }
            .frame(width: landscape ? g.size.width * 0.56 : g.size.width)
            if landscape && lensOnLeft { Spacer(minLength: 0) }
            }
            .offset(y: -g.safeAreaInsets.top)
        }
    }
}

enum PhoneScreen {
    /// In landscape: is the camera end of the phone on the left of the screen?
    /// Interface landscape-right = top of the phone (camera) on the left.
    @MainActor static var lensOnLeft: Bool {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.effectiveGeometry.interfaceOrientation != .landscapeLeft
    }
}

/// Drag to resize the script area; double-tap to expand / restore.
private struct ResizeHandle: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.85))
            Capsule().fill(.white.opacity(0.55)).frame(width: 44, height: 5)
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .accessibilityLabel("Resize script area")
    }
}

private struct PrompterControls: View {
    @Environment(PhoneModel.self) private var model
    let state: PrompterState
    var body: some View {
        VStack(spacing: 2) {
            // Movement: reset · top · slower · play · faster · end
            HStack(spacing: 16) {
                button("arrow.counterclockwise", "Reset — stop and go back to the start") { model.prompterCommand(.reset) }
                button("arrow.up.to.line", "Jump to the top") { model.prompterCommand(.restart) }
                button("tortoise.fill", "Slower") { model.prompterCommand(.slower) }
                button(state.playing ? "pause.fill" : "play.fill", state.playing ? "Pause" : "Play") { model.prompterCommand(.toggle) }
                    .font(.system(size: 19, weight: .semibold))
                button("hare.fill", "Faster") { model.prompterCommand(.faster) }
                button("arrow.down.to.line", "Jump to the end") { model.prompterCommand(.toEnd) }
            }
            // Look: size · speed readout · edit · hide
            HStack(spacing: 16) {
                button("textformat.size.smaller", "Smaller text") { model.prompterCommand(.textSmaller) }
                button("textformat.size.larger", "Larger text") { model.prompterCommand(.textLarger) }
                Text("\(Int(state.wordsPerMinute)) wpm · \(Int(state.phoneFontSize)) pt")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.55))
                    .frame(minWidth: 96)
                button("square.and.pencil", "Edit script") { model.showScriptEditor = true }
                button("xmark", "Hide script") { model.prompterCommand(.hide) }
            }
        }
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.white.opacity(0.88))
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
        .padding(.top, 4)
    }
    private func button(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 26, height: 28).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }
}

/// Write or edit the script on the phone. Saving sends it to the Mac (or keeps it until the Mac connects).
struct ScriptEditor: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @AppStorage("phone.editorFontSize") private var editorFont = 18.0
    @FocusState private var focused: Bool

    init(initial: String) { _text = State(initialValue: initial) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(.system(size: editorFont))
                    .focused($focused)
                    .padding(.horizontal, 12)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("Type or paste your script…").font(.system(size: editorFont))
                                .foregroundStyle(.tertiary).padding(.horizontal, 17).padding(.top, 8).allowsHitTesting(false)
                        }
                    }
                HStack {
                    let words = PrompterState.wordCount(text)
                    let wpm = model.prompter?.wordsPerMinute ?? 140
                    Text("\(words) words · about \(formatMinutes(Double(words) / wpm * 60))")
                    Spacer()
                    Button { editorFont = max(13, editorFont - 2) } label: { Image(systemName: "textformat.size.smaller") }
                    Button { editorFont = min(34, editorFont + 2) } label: { Image(systemName: "textformat.size.larger") }
                        .padding(.leading, 10)
                }
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.bar)
                if !model.isConnected {
                    Text("Not connected — saved on this phone and sent to your Mac when it connects.")
                        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 10)
                        .frame(maxWidth: .infinity, alignment: .leading).background(.bar)
                }
            }
            .navigationTitle("Script")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.isConnected ? "Save & Show" : "Save") { model.saveScript(text); dismiss() }
                        .fontWeight(.semibold)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = false }
                }
            }
            .onAppear { if text.isEmpty { focused = true } }
        }
        .presentationDetents([.large])
    }

    private func formatMinutes(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) s" : "\(s / 60) min \(s % 60) s"
    }
}

private struct PhoneScrollingText: View {
    var text: String
    var progress: Double
    var fontSize: Double
    @Binding var textHeight: CGFloat

    var body: some View {
        GeometryReader { g in
            // Reading line just below the notch / Dynamic Island, nearest the lens.
            let readingLine = max(g.safeAreaInsets.top, 54) + 8
            Text(text)
                .font(.system(size: fontSize, weight: .semibold))
                .lineSpacing(fontSize * 0.2)
                .foregroundStyle(.white)
                .frame(width: g.size.width - 36, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { t in Color.clear.preference(key: PhoneHeightKey.self, value: t.size.height) })
                .offset(x: 18, y: readingLine - CGFloat(progress) * max(1, textHeight - fontSize * 1.2))
                .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0), .init(color: .black, location: 0.3),
                                             .init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .onPreferenceChange(PhoneHeightKey.self) { textHeight = $0 }
        }
    }
}

private struct PhoneHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// MARK: - Overlay

struct Overlay: View {
    @Environment(PhoneModel.self) private var model
    @State private var showPairings = false

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                LinkBadge()
                Spacer(minLength: 4)
                if model.macRecording {
                    Chip { Circle().fill(.red).frame(width: 7, height: 7); Text("REC") }
                        .accessibilityLabel("Recording on the Mac")
                }
                if model.backupRecording {
                    Chip { Circle().fill(.red).frame(width: 7, height: 7); Text("Backup") }
                }
                DeviceStatusChip()
            }
            .padding(.horizontal).padding(.top, 8)

            if case .connected = model.link {
                HStack {
                    Chip {
                        Image(systemName: model.outputSize.width > model.outputSize.height ? "rectangle" : "rectangle.portrait")
                        Text("\(model.outputSize.width)×\(model.outputSize.height)")
                        Text("·").foregroundStyle(.secondary)
                        Text("\(Int(model.fps.rounded())) fps")
                        if model.kbps > 0 {
                            Text("·").foregroundStyle(.secondary)
                            Text(String(format: "%.1f Mb/s", Double(model.kbps) / 1000))
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal)
            }

            if let h = model.orientationHint { Banner(text: h, icon: "rotate.right", color: .blue) }
            if let i = model.interruption { Banner(text: i, icon: "pause.circle.fill", color: .orange) }
            if let e = model.lastError { Banner(text: e, icon: "exclamationmark.triangle.fill", color: .red) }
            if let p = model.pairMessage { Banner(text: p, icon: "checkmark.circle.fill", color: .green) }
            Spacer()
            if case .waiting = model.link { WaitingCard() }

            HStack(alignment: .top) {
                RoundIconButton(icon: "qrcode.viewfinder", label: "Pair") { model.scanning = true; model.pairMessage = nil }
                Spacer()
                RoundIconButton(icon: "laptopcomputer", label: "Macs") { showPairings = true }
                Spacer()
                RoundIconButton(icon: model.prompter == nil ? "text.alignleft" : "text.badge.xmark",
                                label: model.prompter == nil ? "Script" : "Hide script") {
                    if model.prompter != nil { model.prompterCommand(.hide) }
                    else if model.scriptAvailable { model.prompterCommand(.show) }
                    else { model.showScriptEditor = true }   // nothing on the Mac yet: write one here
                }
                .contextMenu { Button("Edit Script", systemImage: "square.and.pencil") { model.showScriptEditor = true } }
                Spacer()
                RoundIconButton(icon: "moon.fill", label: "Screen off") { model.screenDimmed = true }
            }
            .padding(.horizontal, 36).padding(.bottom, 14)
        }
        .sheet(isPresented: $showPairings) { PairingsList().presentationDetents([.medium, .large]) }
    }
}

/// Shown until a Mac connects: what to do next, in three short steps.
struct WaitingCard: View {
    @Environment(PhoneModel.self) private var model
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "macbook.and.iphone").font(.title2)
                Text("Connect to your Mac").font(.headline)
            }
            step(1, "Open **CameraLink** on your Mac.")
            step(2, "Plug in a USB cable — it connects on its own.")
            step(3, model.pairings.isEmpty ? "Or tap **Pair** and scan the QR code to use Wi-Fi."
                                           : "Or stay on the same Wi-Fi as a paired Mac.")
        }
        .font(.subheadline)
        .padding(18)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 20)
    }
    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.caption.weight(.bold)).frame(width: 20, height: 20)
                .background(.white.opacity(0.18), in: Circle())
            Text(text).foregroundStyle(.white.opacity(0.9))
        }
    }
}

struct PermissionCard: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.system(size: 34)).foregroundStyle(.secondary)
            Text("Camera access needed").font(.title3.weight(.semibold))
            Text("CameraLink sends this camera to your Mac. Allow camera and microphone access in Settings.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }
}

/// Viewfinder-style QR scanner frame (matches the app icon's corner brackets).
struct ScanOverlay: View {
    @Environment(PhoneModel.self) private var model
    var body: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 22) {
                Text("Pair with your Mac").font(.title3.weight(.semibold))
                CornerBrackets().stroke(.white, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    .frame(width: 250, height: 250)
                Text("On your Mac, click **Pair iPhone** in CameraLink, then point this camera at the QR code.")
                    .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 40)
                Button("Cancel") { model.scanning = false }.buttonStyle(.bordered).tint(.white)
            }
        }
    }
}

struct CornerBrackets: Shape {
    func path(in r: CGRect) -> Path {
        let a = min(r.width, r.height) * 0.18
        var p = Path()
        for (c, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                            (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
            p.move(to: CGPoint(x: c.x, y: c.y + dy * a)); p.addLine(to: c); p.addLine(to: CGPoint(x: c.x + dx * a, y: c.y))
        }
        return p
    }
}

struct PairingsList: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.pairings.isEmpty {
                        Text("No paired Macs yet.").foregroundStyle(.secondary)
                    }
                    ForEach(model.pairings, id: \.macID) { p in
                        Label(p.macName, systemImage: "laptopcomputer")
                            .swipeActions { Button("Forget", role: .destructive) { model.unpair(p) } }
                    }
                } footer: {
                    Text("Paired Macs can connect over Wi-Fi with encryption. USB works without pairing. Swipe left to forget a Mac.")
                }
            }
            .navigationTitle("Paired Macs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// The phone's own clean preview (AVCaptureVideoPreviewLayer — no extra decode/encode cost). Kept upright in any
/// orientation by Apple's rotation coordinator, which knows both how the phone is held and how the screen is turned.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var coordinator: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?
        private var timer: Timer?

        // The preview connection appears only after the session is configured, and the camera can change:
        // check twice a second (cheap) and follow the coordinator in between.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            timer?.invalidate()
            guard window != nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.sync() }
            sync()
        }

        private func sync() {
            guard let conn = previewLayer.connection,
                  let dev = (conn.inputPorts.first?.input as? AVCaptureDeviceInput)?.device else { return }
            if coordinator?.device != dev {
                let c = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: previewLayer)
                coordinator = c
                observation = c.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] c, _ in
                    let a = c.videoRotationAngleForHorizonLevelPreview
                    DispatchQueue.main.async { self?.applyAngle(a) }
                }
            }
            if let c = coordinator { applyAngle(c.videoRotationAngleForHorizonLevelPreview) }
        }

        private func applyAngle(_ a: CGFloat) {
            guard let c = previewLayer.connection, c.videoRotationAngle != a, c.isVideoRotationAngleSupported(a) else { return }
            c.videoRotationAngle = a
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {}
}
