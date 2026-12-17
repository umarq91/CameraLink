import SwiftUI
import CameraLinkTransport
import CameraLinkMedia

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = true
    @State private var sidebarTab = 0

    var body: some View {
        NavigationSplitView {
            Sidebar(tab: $sidebarTab)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    StageView()
                    TransportBar()
                }
                if showInspector {
                    Divider()
                    Inspector()
                        .frame(width: 300)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .principal) {
                SourcePickers()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                CanvasToolbarPicker()
                Button { model.showPairing = true } label: { Label("Pair iPhone", systemImage: "qrcode") }
                    .help("Pair an iPhone for Wi-Fi")
                Button { showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                    .keyboardShortcut("i", modifiers: [.command, .option])
            }
        }
        .sheet(isPresented: Binding(get: { model.showPairing }, set: { model.showPairing = $0 })) { PairingSheet() }
        .sheet(isPresented: Binding(get: { model.showOBSWizard }, set: { model.showOBSWizard = $0 })) { OBSWizard() }
        .preferredColorScheme(.dark)
        .onChange(of: model.recorder.state) { old, new in
            if new == .recording, old != .paused { model.prompter.recordingStarted() }
            if new == .idle || new == .finishing { model.prompter.recordingStopped() }
        }
    }
}

// MARK: - Stage

struct StageView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Color.black
            PreviewLayerView(renderer: model.preview)
            if model.preview.hasVideo {
                PreviewOverlay(frameSize: model.preview.frameSize, guide: model.guide, showGrid: model.showGrid,
                               showCenter: model.showCenter, face: model.analysis.face, showFace: model.showFaceGuide)
            } else {
                EmptyStage()
            }
            VStack {
                HStack(alignment: .top) {
                    StatusChips()
                    Spacer()
                    if model.recorder.state == .recording || model.recorder.state == .paused { RecordingBadge() }
                }
                Spacer()
                VStack(spacing: 6) {
                    if let w = model.orientationWarning, model.preview.hasVideo {
                        Label(w, systemImage: "rotate.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(.blue.opacity(0.75), in: Capsule())
                    }
                    if let w = model.analysis.exposureWarning, model.preview.hasVideo {
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold)).foregroundStyle(.yellow)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.6), in: Capsule())
                    }
                    if model.showFaceGuide && model.preview.hasVideo { FramingHint(face: model.analysis.face) }
                }
            }
            .padding(14)
            if case .countdown(let n) = model.recorder.state {
                Text("\(n)").font(.system(size: 160, weight: .thin, design: .rounded)).foregroundStyle(.white)
                    .shadow(radius: 20).transition(.opacity)
            }
        }
        .clipped()
    }
}

struct EmptyStage: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: 18) {
            AppIconImage().frame(width: 96, height: 96).shadow(color: .black.opacity(0.5), radius: 18, y: 8)
            switch model.connection.phase {
            case .idle:
                Text("Connect your iPhone").font(.title2.weight(.semibold))
                VStack(alignment: .leading, spacing: 10) {
                    OnboardStep(n: 1, icon: "iphone", text: "Open **CameraLink** on your iPhone.")
                    OnboardStep(n: 2, icon: "cable.connector", text: "Plug it in with a cable for the best quality — it connects on its own.")
                    OnboardStep(n: 3, icon: "wifi", text: "Or click **Pair iPhone** (⌘K) and scan the QR code to use Wi-Fi.")
                }
                .padding(18)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.08)))
                .frame(width: 440)
                Button { model.showPairing = true } label: { Label("Pair iPhone", systemImage: "qrcode") }
                    .controlSize(.large)
            case .connecting(let name):
                PhaseLine(text: "Connecting to \(name)…")
            case .connected:
                PhaseLine(text: "Waiting for video…")
            case .reconnecting(let reason, let attempt):
                if reason.contains("refused by device") {
                    Text("Open CameraLink on your iPhone").font(.title3.weight(.semibold))
                    Text("The iPhone is plugged in, but the app isn't running. Unlock it and open CameraLink — this connects automatically.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                    ProgressView().controlSize(.small).padding(.top, 4)
                } else {
                    PhaseLine(text: "Reconnecting (attempt \(attempt))…")
                    Text(reason).font(.caption).foregroundStyle(.tertiary).lineLimit(2).frame(maxWidth: 360)
                }
            case .failed(let reason):
                Text("Could not connect").font(.title3.weight(.semibold))
                Text(reason).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            }
        }
        .padding(30)
    }
}

private struct PhaseLine: View {
    var text: String
    var body: some View {
        HStack(spacing: 10) { ProgressView().controlSize(.small); Text(text).foregroundStyle(.secondary) }
    }
}

private struct OnboardStep: View {
    var n: Int
    var icon: String
    var text: LocalizedStringKey
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
            // No vertical fixedSize here: during min-size layout it would wrap at zero width and force a huge window height.
            Text(text).font(.callout).foregroundStyle(.white.opacity(0.88)).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The app's own icon, so onboarding matches the Dock.
struct AppIconImage: View {
    var body: some View { Image(nsImage: NSApplication.shared.applicationIconImage).resizable().interpolation(.high) }
}

struct StatusChips: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if model.isConnected, let kind = model.connection.current?.kind {
            HStack(spacing: 6) {
                Chip(text: kind.rawValue, icon: kind == .usb ? "cable.connector" : (kind == .wifi ? "wifi" : "network"))
                Chip(text: "\(model.stats.width)×\(model.stats.height)", icon: nil)
                Chip(text: String(format: "%.0f fps", model.stats.fps), icon: nil)
                Chip(text: String(format: "%.1f Mb/s", Double(model.stats.kbps) / 1000), icon: nil)
                Chip(text: String(format: "%.0f ms", max(0, model.stats.latencyMs)), icon: "timer")
                    .help("Capture-to-receive latency (clock-synced), RTT \(String(format: "%.1f", model.stats.rttMs)) ms")
                if model.stats.droppedFrames > 0 { Chip(text: "\(model.stats.droppedFrames) dropped", icon: "exclamationmark.triangle", tint: .orange) }
                if let s = model.status {
                    Chip(text: "\(Int(s.battery * 100))%", icon: s.charging ? "battery.100.bolt" : "battery.75", tint: s.battery < 0.15 && !s.charging ? .red : nil)
                    if s.thermal == .serious || s.thermal == .critical { Chip(text: "Hot", icon: "thermometer.high", tint: .red) }
                }
            }
        }
    }
}

struct Chip: View {
    var text: String
    var icon: String?
    var tint: Color? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).imageScale(.small) }
            Text(text).monospacedDigit()
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tint ?? .white.opacity(0.92))
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.10)))
    }
}

struct RecordingBadge: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(model.recorder.state == .paused ? .yellow : .red).frame(width: 9, height: 9)
            Text(model.recorder.state == .paused ? "PAUSED" : "REC").font(.caption.weight(.bold))
            Text(formatDuration(model.recorder.elapsed)).font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 11).padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder((model.recorder.state == .paused ? Color.yellow : .red).opacity(0.6)))
    }
}

func formatDuration(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
}

// MARK: - Transport bar

struct TransportBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text(formatDuration(model.recorder.elapsed)).font(.system(size: 22, weight: .light, design: .monospaced))
                Text(recordingCaption).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 170, alignment: .leading)

            Spacer()
            Button { model.togglePause() } label: {
                Image(systemName: model.recorder.state == .paused ? "play.fill" : "pause.fill").frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .disabled(!(model.recorder.state == .recording || model.recorder.state == .paused))
            .help("Pause / resume (⌘P)")

            RecordButton()

            Button { Task { await model.recorder.stop() } } label: { Image(systemName: "stop.fill").frame(width: 34, height: 34) }
                .buttonStyle(.plain)
                .disabled(!(model.recorder.state == .recording || model.recorder.state == .paused))
            Spacer()

            AudioMeter(level: model.audio.level, peak: model.audio.peakHold).frame(width: 150, height: 10)
            VStack(alignment: .trailing, spacing: 2) {
                DestinationButton()
                Text(ByteCountFormatter.string(fromByteCount: model.recorder.freeBytes, countStyle: .file) + " free · " + remainingCaption)
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 250, alignment: .trailing)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Color(white: 0.085))
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.07)).frame(height: 1) }
        .overlay(alignment: .top) {
            if let e = model.recorder.lastError {
                Text(e).font(.caption).foregroundStyle(.white).padding(6).background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 4)).offset(y: -34)
            }
        }
    }

    var recordingCaption: String {
        switch model.recorder.state {
        case .idle: return model.isConnected ? "Ready · \(model.recorder.container.rawValue.uppercased())" : "Not connected"
        case .countdown(let n): return "Starting in \(n)…"
        case .recording: return model.recorder.segmentCount > 1 ? "Recording · segment \(model.recorder.segmentCount)" : "Recording"
        case .paused: return "Paused"
        case .finishing: return "Finalizing file…"
        }
    }

    var remainingCaption: String {
        let bps = Double(max(model.config.bitrateKbps, 1000)) * 1000 / 8 + 40_000
        let secs = Double(model.recorder.freeBytes) / bps
        return "≈ \(Int(secs / 3600))h \(Int(secs / 60) % 60)m left"
    }
}

struct RecordButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let active = model.recorder.state == .recording || model.recorder.state == .paused
        Button { model.toggleRecord() } label: {
            ZStack {
                Circle().strokeBorder(.white.opacity(0.85), lineWidth: 3).frame(width: 52, height: 52)
                RoundedRectangle(cornerRadius: active ? 5 : 20).fill(.red).frame(width: active ? 22 : 40, height: active ? 22 : 40)
                    .shadow(color: .red.opacity(active ? 0.7 : 0), radius: 10)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!model.isConnected && model.recorder.state == .idle)
        .help("Record / stop (⌘R)")
        .animation(.easeOut(duration: 0.15), value: active)
    }
}

struct AudioMeter: View {
    var level: AudioLevel
    var peak: Float
    var body: some View {
        GeometryReader { g in
            let norm: (Float) -> CGFloat = { CGFloat(max(0, min(1, ($0 + 60) / 60))) }
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.18))
                RoundedRectangle(cornerRadius: 2)
                    .fill(LinearGradient(stops: [.init(color: .green, location: 0), .init(color: .green, location: 0.7),
                                                 .init(color: .yellow, location: 0.85), .init(color: .red, location: 1)],
                                         startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * norm(level.rmsDB)) }
                Rectangle().fill(.white).frame(width: 2).offset(x: g.size.width * norm(peak) - 1)
            }
        }
        .help(String(format: "RMS %.0f dBFS · peak %.0f dBFS", level.rmsDB, peak))
    }
}

/// Where takes are saved, always visible; click to reveal, menu to change.
struct DestinationButton: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let folder = model.recorder.takeFolder
        Menu {
            Button("Show in Finder") { reveal(folder) }
            Button("Change Folder…") { chooseRecordingFolder(model) }
            Divider()
            Text(folder.path)
        } label: {
            Label(displayName(folder), systemImage: "folder.fill")
                .font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
        } primaryAction: { reveal(folder) }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 250, alignment: .trailing)
        .help("Recordings are saved to \(folder.path) — click to open, arrow to change")
    }
    private func reveal(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    /// Short form for the bar, e.g. "Movies › CameraLink › 2026-12-16"; the full path is in the menu and tooltip.
    private func displayName(_ url: URL) -> String {
        url.pathComponents.suffix(3).joined(separator: " › ")
    }
}

@MainActor func chooseRecordingFolder(_ model: AppModel) {
    let p = NSOpenPanel()
    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
    p.prompt = "Save Recordings Here"
    p.directoryURL = model.recorder.destination
    if p.runModal() == .OK, let u = p.url { model.recorder.destination = u }
}

/// Camera and microphone selection, always reachable from the toolbar.
struct SourcePickers: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var audio = model.audio
        HStack(spacing: 10) {
            Picker(selection: Binding(get: { model.config.cameraID ?? "" }, set: { model.config.cameraID = $0 })) {
                if model.cameras.isEmpty { Text("No iPhone camera").tag(model.config.cameraID ?? "") }
                ForEach(model.cameras) { Text($0.name).tag($0.id) }
            } label: { Image(systemName: "camera") }
            .frame(width: 210)
            .disabled(model.cameras.isEmpty)
            .help("iPhone camera / lens")
            Picker(selection: $audio.selectedID) {
                ForEach(model.audio.inputs) { Text($0.name).tag($0.id) }
                Divider()
                Text("iPhone microphone").tag(AudioCapture.phoneMicID)
            } label: { Image(systemName: "mic") }
            .frame(width: 210)
            .onChange(of: model.audio.selectedID) { _, _ in model.pushConfig() }
            .help("Microphone recorded with the video")
        }
        .labelStyle(.iconOnly)
    }
}

// MARK: - Sidebar

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var tab: Int

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) { Text("Devices").tag(0); Text("Takes").tag(1) }
                .pickerStyle(.segmented).labelsHidden().padding(10)
            if tab == 0 { DeviceList() } else { TakesList() }
        }
    }
}

struct DeviceList: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showDeveloperDevices") private var showDeveloper = false
    var body: some View {
        List {
            Section("USB") {
                if model.connection.usbDevices.isEmpty { EmptyRow(text: "Plug in an iPhone") }
                ForEach(model.connection.usbDevices) { DeviceRow(device: $0) }
            }
            Section("Wi-Fi") {
                if model.connection.wifiDevices.isEmpty { EmptyRow(text: "Searching nearby…", spinning: true) }
                ForEach(model.connection.wifiDevices) { DeviceRow(device: $0) }
            }
            if showDeveloper || model.connection.current?.kind == .direct {
                Section("Developer") { DeviceRow(device: model.connection.directDevice) }
            }
        }
        .listStyle(.sidebar)
    }
}

private struct EmptyRow: View {
    var text: String
    var spinning = false
    var body: some View {
        HStack(spacing: 8) {
            if spinning { ProgressView().controlSize(.mini) }
            Text(text)
        }
        .font(.callout).foregroundStyle(.tertiary)
    }
}

struct DeviceRow: View {
    @Environment(AppModel.self) private var model
    let device: DeviceEntry
    var body: some View {
        let isCurrent = model.connection.current?.id == device.id
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: device.kind == .direct ? "hammer" : "iphone")
                    .font(.system(size: 17)).frame(width: 22)
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                if device.kind != .direct {
                    Image(systemName: device.kind == .usb ? "cable.connector" : "wifi")
                        .font(.system(size: 7, weight: .bold)).padding(2)
                        .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                        .offset(x: 5, y: 3)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(isCurrent ? (model.hello?.deviceName ?? device.name) : device.name).lineLimit(1)
                Text(isCurrent ? phaseText : (device.kind == .usb ? "USB · click to connect" : device.kind == .wifi ? "Wi-Fi · click to connect" : "Test sender on this Mac"))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if isCurrent {
                Circle().fill(dotColor).frame(width: 7, height: 7)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 1) { if !isCurrent { model.connection.connect(to: device) } }
        .contextMenu {
            if isCurrent { Button("Disconnect") { model.connection.disconnect() } }
            else { Button("Connect") { model.connection.connect(to: device) } }
        }
    }
    var dotColor: Color {
        switch model.connection.phase {
        case .connected: .green
        case .failed: .red
        default: .orange
        }
    }
    var phaseText: String {
        switch model.connection.phase {
        case .idle: "Idle"
        case .connecting: "Connecting…"
        case .connected: "Live · \(device.kind == .usb ? "USB" : device.kind == .wifi ? "Wi-Fi" : "Local")"
        case .reconnecting(let r, _): r.contains("refused by device") ? "Open CameraLink on the iPhone" : "Reconnecting…"
        case .failed: "Failed"
        }
    }
}
