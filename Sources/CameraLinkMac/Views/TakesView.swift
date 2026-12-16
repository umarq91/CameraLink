import SwiftUI
import AVKit
import AppKit
import AVFoundation
import CameraLinkMedia

struct TakesList: View {
    @Environment(AppModel.self) private var model
    @State private var selected: TakeMetadata?

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selected) {
                if model.recorder.takes.isEmpty { Text("No takes yet").foregroundStyle(.tertiary) }
                ForEach(model.recorder.takes) { take in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(take.name).lineLimit(1)
                            if take.status == .recovered { Text("RECOVERED").font(.caption2.weight(.bold)).foregroundStyle(.orange) }
                        }
                        Text("\(formatDuration(take.duration)) · \(take.width)×\(take.height) · \(take.codec)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .tag(take)
                }
            }
            .listStyle(.sidebar)
            .onAppear { model.recorder.refreshTakes() }
        }
        .sheet(item: $selected) { TakeDetail(take: $0) }
    }
}

struct TakeDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let take: TakeMetadata
    @State private var player = AVPlayer()
    @State private var name = ""
    @State private var notes = ""
    @State private var trimStart = 0.0
    @State private var trimEnd = 0.0
    @State private var duration = 0.0
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Name", text: $name).textFieldStyle(.plain).font(.title3.weight(.semibold))
                Button("Rename") { model.recorder.rename(take, to: name); dismiss() }.disabled(name == take.name)
            }
            PlayerView(player: player).frame(height: 420).background(.black)
            if duration > 0 {
                HStack {
                    Text("Trim").font(.callout)
                    Slider(value: $trimStart, in: 0...duration) { Text("Start") }
                    Slider(value: $trimEnd, in: 0...duration) { Text("End") }
                }
                HStack {
                    Text("\(formatDuration(trimStart)) – \(formatDuration(trimEnd))").font(.caption.monospacedDigit())
                    Spacer()
                    Button("Save trimmed copy") { Task { await trim() } }.disabled(trimEnd <= trimStart || (trimStart == 0 && trimEnd == duration))
                }
            }
            TextField("Notes", text: $notes, axis: .vertical).lineLimit(2...4)
            if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Show in Finder") { if let u = model.recorder.url(for: take) { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
                Menu("Open in…") {
                    ForEach(editors, id: \.0) { e in Button(e.0) { open(with: e.1) } }
                }
                .fixedSize()
                Spacer()
                Button("Close") { saveNotes(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 560)
        .task {
            name = take.name; notes = take.notes
            guard let u = model.recorder.url(for: take) else { status = "File not found"; return }
            player.replaceCurrentItem(with: AVPlayerItem(url: u))
            if let d = try? await AVURLAsset(url: u).load(.duration).seconds, d.isFinite { duration = d; trimEnd = d }
        }
    }

    private var editors: [(String, String)] {
        [("Final Cut Pro", "com.apple.FinalCut"), ("CapCut", "com.lemon.lvoverseas"), ("DaVinci Resolve", "com.blackmagic-design.DaVinciResolve"),
         ("QuickTime Player", "com.apple.QuickTimePlayerX"), ("iMovie", "com.apple.iMovieApp")]
            .filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.1) != nil }
    }

    private func open(with bundleID: String) {
        guard let u = model.recorder.url(for: take), let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.open([u], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    private func saveNotes() {
        guard notes != take.notes else { return }
        var t = take; t.notes = notes
        model.recorder.update(t)
    }

    private func trim() async {
        guard let src = model.recorder.url(for: take) else { return }
        let dst = src.deletingPathExtension().appendingPathExtension("trimmed").appendingPathExtension(src.pathExtension)
        status = "Trimming (lossless, starts at nearest keyframe)…"
        do {
            try await MovieExport.trim(src, to: dst, range: CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                                                         end: CMTime(seconds: trimEnd, preferredTimescale: 600)),
                                       fileType: src.pathExtension == "mp4" ? .mp4 : .mov)
            status = "Saved \(dst.lastPathComponent)"
        } catch { status = "Trim failed: \(error.localizedDescription)" }
    }
}

/// AppKit's player view. SwiftUI's `VideoPlayer` aborts at launch of the view on this macOS
/// (crash inside _AVKit_SwiftUI while building its type metadata), so we host AVPlayerView directly.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.videoGravity = .resizeAspect
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) { v.player?.pause() }
}
