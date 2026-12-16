import SwiftUI
import AppKit
import CameraLinkCore

// MARK: - Inspector "Script" tab

struct ScriptPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    @AppStorage("prompter.editorHeight") private var editorHeight = 220.0
    @AppStorage("prompter.editorFont") private var editorFont = 13.0
    @State private var dragStart: Double?

    var body: some View {
        @Bindable var p = model.prompter
        PanelSection(title: "Script") {
            ScriptTextEditor(text: $p.text, fontSize: editorFont)
                .frame(height: editorHeight)
            // Drag to make the editor taller or shorter.
            Capsule().fill(.white.opacity(0.25)).frame(width: 36, height: 4)
                .frame(maxWidth: .infinity).frame(height: 10)
                .contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1)
                    .onChanged { v in
                        let start = dragStart ?? editorHeight; dragStart = start
                        editorHeight = min(900, max(120, start + v.translation.height))
                    }
                    .onEnded { _ in dragStart = nil })
                .help("Drag to resize the editor")
            HStack(spacing: 8) {
                Text("\(p.state.wordCount) words · \(formatShort(p.state.duration))").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button { editorFont = max(10, editorFont - 1) } label: { Image(systemName: "textformat.size.smaller") }
                    .help("Smaller editor text")
                Button { editorFont = min(28, editorFont + 1) } label: { Image(systemName: "textformat.size.larger") }
                    .help("Larger editor text")
                Button { openWindow(id: "script-editor") } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .help("Open the script in a large editor window")
                Button("Clear") { p.text = "" }.disabled(p.text.isEmpty)
            }
            .buttonStyle(.borderless).controlSize(.small)
        }
        PanelSection(title: "Show on") {
            Button { openWindow(id: "prompter") } label: { Label("Open Teleprompter Window", systemImage: "text.alignleft") }
                .disabled(!p.hasScript)
            Toggle(isOn: $p.showOnPhone) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show on iPhone")
                    Text("Text appears at the top of the phone, under the front camera, so you read while looking at the lens. You can also turn it on from the phone (Script button) and tap the text there to play or pause.")
                        .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!model.isConnected || !p.hasScript)
            if p.showOnPhone {
                LabeledSlider(title: "Phone text size", value: $p.phoneFontSize, range: PrompterLimits.phoneFontSize, format: { "\(Int($0)) pt" }) { _ in }
                Toggle("Mirror (glass teleprompter rig)", isOn: $p.mirrored)
            }
        }
        PanelSection(title: "Playback") {
            PrompterTransport()
            LabeledSlider(title: "Speed", value: Binding(get: { p.wordsPerMinute }, set: { p.wordsPerMinute = $0 }),
                          range: 60...260, format: { "\(Int($0)) wpm" }) { _ in }
            Toggle("Start scrolling when recording starts", isOn: $p.startWithRecording)
            Text("Space plays or pauses in the teleprompter window. ↑ ↓ jump, ← → change speed.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PrompterTransport: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let p = model.prompter
        VStack(spacing: 6) {
            // Drag to move anywhere in the script.
            Slider(value: Binding(get: { p.progress }, set: { p.seek(to: $0) }), in: 0...1)
                .controlSize(.small)
                .help("Drag to scroll through the script")
            HStack {
                Button { p.reset() } label: { Image(systemName: "arrow.counterclockwise") }.help("Reset — stop and go back to the start")
                Button { p.restart() } label: { Image(systemName: "arrow.up.to.line") }.help("Jump to the top")
                Button { p.nudge(words: -15) } label: { Image(systemName: "gobackward.15") }.help("Back a few lines")
                Button { p.toggle() } label: { Image(systemName: p.isPlaying ? "pause.fill" : "play.fill").frame(width: 30) }
                    .keyboardShortcut(.return, modifiers: [.command, .option])
                    .help("Play / pause (⌥⌘↩)")
                Button { p.nudge(words: 15) } label: { Image(systemName: "goforward.15") }.help("Forward a few lines")
                Button { p.toEnd() } label: { Image(systemName: "arrow.down.to.line") }.help("Jump to the end")
                Spacer()
                Text(formatShort(p.remaining) + " left").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(!p.hasScript)
        }
    }
}

func formatShort(_ t: TimeInterval) -> String {
    let s = Int(t.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}

/// Plain script editor with a placeholder.
struct ScriptTextEditor: View {
    @Binding var text: String
    var fontSize: Double
    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(.system(size: fontSize))
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 6))
            if text.isEmpty {
                Text("Type or paste your script…").font(.system(size: fontSize))
                    .foregroundStyle(.tertiary).padding(9).allowsHitTesting(false)
            }
        }
    }
}

/// Large, freely resizable window for writing the script (opened from the Script tab).
struct ScriptEditorWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage("prompter.windowEditorFont") private var font = 18.0
    var body: some View {
        @Bindable var p = model.prompter
        VStack(spacing: 0) {
            ScriptTextEditor(text: $p.text, fontSize: font).padding(12)
            HStack(spacing: 10) {
                Text("\(p.state.wordCount) words · about \(formatShort(p.state.duration)) at \(Int(p.wordsPerMinute)) wpm")
                    .foregroundStyle(.secondary)
                Spacer()
                Button { font = max(11, font - 2) } label: { Image(systemName: "textformat.size.smaller") }
                Text("\(Int(font)) pt").monospacedDigit().foregroundStyle(.secondary)
                Button { font = min(48, font + 2) } label: { Image(systemName: "textformat.size.larger") }
            }
            .buttonStyle(.borderless).font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color(white: 0.09))
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 420, minHeight: 300)
    }
}

// MARK: - Teleprompter window

/// Large scrolling script for the Mac screen. Opened deliberately from the Script tab or the View menu.
struct PrompterWindow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let p = model.prompter
        ZStack(alignment: .bottom) {
            Color.black
            if p.hasScript {
                ScrollingScript(text: p.text, progress: p.progress, fontSize: p.macFontSize, mirrored: false,
                                onScroll: { p.scroll(points: $0, span: $1) }, onClick: { p.toggle() })
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "text.alignleft").font(.largeTitle).foregroundStyle(.tertiary)
                    Text("No script yet").font(.title3.weight(.semibold))
                    Text("Paste your script in the Script tab of the inspector (right panel of the main window).")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 14) {
                Button { p.reset() } label: { Image(systemName: "arrow.counterclockwise") }.help("Reset — stop and go back to the start")
                Button { p.restart() } label: { Image(systemName: "arrow.up.to.line") }.help("Top (Home)")
                Button { p.toggle() } label: { Image(systemName: p.isPlaying ? "pause.fill" : "play.fill") }.help("Play / pause (Space)")
                Button { p.toEnd() } label: { Image(systemName: "arrow.down.to.line") }.help("End (End key)")
                Divider().frame(height: 14)
                Button { p.wordsPerMinute -= 10 } label: { Image(systemName: "tortoise.fill") }
                Text("\(Int(p.wordsPerMinute)) wpm").monospacedDigit().frame(width: 64)
                Button { p.wordsPerMinute += 10 } label: { Image(systemName: "hare.fill") }
                Divider().frame(height: 14)
                Button { p.macFontSize = max(20, p.macFontSize - 4) } label: { Image(systemName: "textformat.size.smaller") }
                Button { p.macFontSize = min(96, p.macFontSize + 4) } label: { Image(systemName: "textformat.size.larger") }
                if p.showOnPhone {
                    Divider().frame(height: 14)
                    Label("On iPhone", systemImage: "iphone").foregroundStyle(.green)
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 14)
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 480, minHeight: 300)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.space) { p.toggle(); return .handled }
        .onKeyPress(.home) { p.restart(); return .handled }
        .onKeyPress(.end) { p.toEnd(); return .handled }
        .onKeyPress(.pageUp) { p.nudge(words: -40); return .handled }
        .onKeyPress(.pageDown) { p.nudge(words: 40); return .handled }
        .onKeyPress("r") { p.reset(); return .handled }
        .onKeyPress(.upArrow) { p.nudge(words: -10); return .handled }
        .onKeyPress(.downArrow) { p.nudge(words: 10); return .handled }
        .onKeyPress(.leftArrow) { p.wordsPerMinute -= 10; return .handled }
        .onKeyPress(.rightArrow) { p.wordsPerMinute += 10; return .handled }
        .onAppear { p.windowOpen = true }
        .onDisappear { p.windowOpen = false }
    }
}

/// The scrolling text itself — the reading line sits a quarter of the way down, marked by a soft band.
struct ScrollingScript: View {
    var text: String
    var progress: Double
    var fontSize: Double
    var mirrored: Bool
    /// Trackpad / mouse-wheel / click-drag scrolling: (points moved, scrollable height).
    var onScroll: ((Double, Double) -> Void)? = nil
    var onClick: (() -> Void)? = nil
    @State private var textHeight: CGFloat = 1

    var body: some View {
        GeometryReader { g in
            let readingLine = g.size.height * 0.25
            ZStack(alignment: .top) {
                Text(text.isEmpty ? " " : text)
                    .font(.system(size: fontSize, weight: .semibold))
                    .lineSpacing(fontSize * 0.25)
                    .foregroundStyle(.white)
                    .frame(width: g.size.width - 48, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { t in Color.clear.preference(key: HeightKey.self, value: t.size.height) })
                    .offset(y: readingLine - CGFloat(progress) * max(1, textHeight - fontSize * 1.3))
                    .frame(maxWidth: .infinity)
                // Reading-line marker.
                Rectangle().fill(.white.opacity(0.06)).frame(height: fontSize * 1.4).offset(y: readingLine - fontSize * 0.15)
                    .allowsHitTesting(false)
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .top)
            .clipped()
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                         .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .scaleEffect(x: mirrored ? -1 : 1)
            .overlay {
                if let onScroll {
                    ScrollCatcher(onScroll: { onScroll($0, Double(max(1, textHeight - fontSize * 1.3))) }, onClick: onClick)
                }
            }
            .onPreferenceChange(HeightKey.self) { textHeight = $0 }
        }
    }
    private struct HeightKey: PreferenceKey {
        static let defaultValue: CGFloat = 1
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
    }
}

/// Turns trackpad / mouse-wheel scrolling and click-dragging into script movement (SwiftUI has no raw wheel events).
private struct ScrollCatcher: NSViewRepresentable {
    var onScroll: (Double) -> Void
    var onClick: (() -> Void)?
    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ v: CatcherView, context: Context) { v.onScroll = onScroll; v.onClick = onClick }

    final class CatcherView: NSView {
        var onScroll: ((Double) -> Void)?
        var onClick: (() -> Void)?
        private var lastDrag: NSPoint?
        private var moved = false
        override func scrollWheel(with e: NSEvent) {
            // Same direction as scrolling a document (the system already applies the natural-scrolling setting).
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 12
            onScroll?(-Double(dy))
        }
        override func mouseDown(with e: NSEvent) { lastDrag = e.locationInWindow; moved = false }
        override func mouseDragged(with e: NSEvent) {
            guard let last = lastDrag else { return }
            let dy = e.locationInWindow.y - last.y        // window y grows upward; dragging up = forward
            if abs(dy) > 0 { moved = true }
            lastDrag = e.locationInWindow
            onScroll?(Double(dy))
        }
        override func mouseUp(with e: NSEvent) { if !moved { onClick?() }; lastDrag = nil }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }
}
