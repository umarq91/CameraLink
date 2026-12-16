import Foundation
import Observation
import CameraLinkCore

/// Mac-side teleprompter. Nothing is shown anywhere until the user opens the teleprompter window or
/// turns on "Show on iPhone"; the phone receives the script only while that toggle is on.
@MainActor @Observable
final class PrompterController {
    /// Last state sent/applied; `progress` is the position at `anchor`.
    private(set) var state: PrompterState
    private var anchor = Date()
    /// Live position, updated ~30×/s while playing (drives the Mac window).
    private(set) var progress: Double = 0
    var startWithRecording: Bool = UserDefaults.standard.object(forKey: "prompter.startWithRecording") as? Bool ?? true {
        didSet { UserDefaults.standard.set(startWithRecording, forKey: "prompter.startWithRecording") }
    }
    var macFontSize: Double = UserDefaults.standard.object(forKey: "prompter.macFontSize") as? Double ?? 40 {
        didSet { UserDefaults.standard.set(macFontSize, forKey: "prompter.macFontSize") }
    }

    /// Sends a message to the phone (set by AppModel).
    @ObservationIgnored var send: ((ControlMessage) -> Void)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var textSendWork: DispatchWorkItem?

    init() {
        let d = UserDefaults.standard
        // The script persists; "show on phone" and playback always start off — showing text on the phone is deliberate.
        state = PrompterState(text: d.string(forKey: "prompter.text") ?? "",
                              wordsPerMinute: d.object(forKey: "prompter.wpm") as? Double ?? 140,
                              phoneFontSize: d.object(forKey: "prompter.phoneFont") as? Double ?? 30,
                              mirrored: d.bool(forKey: "prompter.mirrored"))
    }

    // MARK: Editing

    var text: String {
        get { state.text }
        set {
            state.text = newValue
            UserDefaults.standard.set(newValue, forKey: "prompter.text")
            // Debounce while typing.
            textSendWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.publish() }
            textSendWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
        }
    }
    var wordsPerMinute: Double {
        get { state.wordsPerMinute }
        set { rebase(); state.wordsPerMinute = newValue.clamped(PrompterLimits.wordsPerMinute); UserDefaults.standard.set(state.wordsPerMinute, forKey: "prompter.wpm"); publish() }
    }
    var phoneFontSize: Double {
        get { state.phoneFontSize }
        set { state.phoneFontSize = newValue.clamped(PrompterLimits.phoneFontSize); UserDefaults.standard.set(newValue, forKey: "prompter.phoneFont"); publish() }
    }
    var mirrored: Bool {
        get { state.mirrored }
        set { state.mirrored = newValue; UserDefaults.standard.set(newValue, forKey: "prompter.mirrored"); publish() }
    }
    var showOnPhone: Bool {
        get { state.showOnPhone }
        set { rebase(); state.showOnPhone = newValue; publish(force: true) }
    }
    var isPlaying: Bool { state.playing }
    var hasScript: Bool { !state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var remaining: TimeInterval { state.duration * (1 - progress) }

    // MARK: Transport

    func play() {
        guard hasScript else { return }
        rebase()
        if progress >= 1 { state.progress = 0; progress = 0 }
        state.playing = true
        publish()
        startTimer()
    }
    func pause() { rebase(); state.playing = false; publish(); stopTimer() }
    func toggle() { isPlaying ? pause() : play() }
    func restart() { state.progress = 0; progress = 0; anchor = Date(); publish() }
    /// Jump by a number of words (negative = back).
    func nudge(words: Int) {
        rebase()
        let total = Double(max(1, state.wordCount))
        state.progress = min(1, max(0, state.progress + Double(words) / total))
        progress = state.progress
        publish()
    }
    /// Stop and go back to the first line, ready for a new take.
    func reset() { rebase(); state.playing = false; state.progress = 0; progress = 0; stopTimer(); publish() }
    /// Scroll by a distance in points of `span` (the scrollable height of the text): the trackpad / drag.
    func scroll(points: Double, span: Double) { guard hasScript, span > 0 else { return }; seek(to: progress + points / span) }
    /// Jump to the last line and stop there.
    func toEnd() { if isPlaying { pause() }; seek(to: 1) }
    func seek(to p: Double) { rebase(); state.progress = min(1, max(0, p)); progress = state.progress; publish() }

    func recordingStarted() { if startWithRecording && hasScript && (showOnPhone || windowOpen) && !isPlaying { play() } }
    func recordingStopped() { if isPlaying { pause() } }
    var windowOpen = false

    /// Re-send everything (after the phone reconnects).
    func resend() { publish(force: true) }

    // MARK: Internals

    /// Fold elapsed playback into `state.progress` so the next message carries the current position.
    private func rebase() {
        let now = Date()
        state.progress = state.progress(after: now.timeIntervalSince(anchor))
        anchor = now
        progress = state.progress
    }

    private func publish(force: Bool = false) {
        anchor = Date()
        // The script text leaves the Mac only while "Show on iPhone" is on. Otherwise the phone just learns that
        // a script exists, so it can offer a Script button.
        var s = state
        s.scriptAvailable = hasScript
        if !s.showOnPhone { s.text = "" }
        send?(.prompter(s))
    }

    /// Commands from the phone's teleprompter controls.
    func handle(_ cmd: PrompterCommand) {
        switch cmd {
        case .show: if hasScript { showOnPhone = true }
        case .hide: showOnPhone = false
        case .toggle: toggle()
        case .restart: restart()
        case .back: nudge(words: -12)
        case .forward: nudge(words: 12)
        case .slower: wordsPerMinute -= 10
        case .faster: wordsPerMinute += 10
        case .textSmaller: phoneFontSize -= 2
        case .textLarger: phoneFontSize += 2
        case .toEnd: toEnd()
        case .reset: reset()
        }
    }

    /// A script written on the phone replaces the Mac's and starts from the top.
    func replaceScriptFromPhone(_ newText: String) {
        textSendWork?.cancel()
        state.text = newText
        UserDefaults.standard.set(newText, forKey: "prompter.text")
        if isPlaying { pause() }
        restart()   // publishes
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.progress = self.state.progress(after: Date().timeIntervalSince(self.anchor))
                if self.progress >= 1 { self.rebase(); self.state.playing = false; self.publish(); self.stopTimer() }
            }
        }
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }
}

extension Double {
    func clamped(_ r: ClosedRange<Double>) -> Double { Swift.min(r.upperBound, Swift.max(r.lowerBound, self)) }
}
