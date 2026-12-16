import Foundation

/// Teleprompter actions the iPhone can ask for (iPhone → Mac); the Mac stays the single owner of the state.
public enum PrompterCommand: String, Codable, Sendable {
    case show, hide, toggle, restart, back, forward, slower, faster, textSmaller, textLarger, toEnd, reset
}

/// Teleprompter state, owned by the Mac. Its text reaches the iPhone only while `showOnPhone` is on.
///
/// Position is a fraction of the script (0…1) rather than points, because the Mac and the phone wrap
/// the text differently. Speed is words per minute, so both screens read at the same pace; each side
/// advances `progress` locally from the last state it received (no per-frame network traffic).
public enum PrompterLimits {
    public static let phoneFontSize: ClosedRange<Double> = 18...64
    public static let wordsPerMinute: ClosedRange<Double> = 40...300
}

public struct PrompterState: Codable, Equatable, Sendable {
    public var text: String
    public var showOnPhone: Bool
    public var playing: Bool
    /// 0…1 through the script at the moment this state was produced.
    public var progress: Double
    public var wordsPerMinute: Double
    /// Text size on the phone, in points.
    public var phoneFontSize: Double
    /// Horizontal mirror for beam-splitter (glass) teleprompter rigs.
    public var mirrored: Bool
    /// The Mac has a script ready, even while it isn't shown on the phone (the text itself is withheld until shown).
    /// Optional so older builds that don't send it still decode.
    public var scriptAvailable: Bool?

    public init(text: String = "", showOnPhone: Bool = false, playing: Bool = false, progress: Double = 0,
                wordsPerMinute: Double = 140, phoneFontSize: Double = 30, mirrored: Bool = false) {
        self.text = text; self.showOnPhone = showOnPhone; self.playing = playing; self.progress = progress
        self.wordsPerMinute = wordsPerMinute; self.phoneFontSize = phoneFontSize; self.mirrored = mirrored
    }

    public var wordCount: Int { Self.wordCount(text) }

    /// Seconds to read the whole script at the current speed.
    public var duration: TimeInterval {
        let w = max(1, wordCount)
        return Double(w) / max(20, wordsPerMinute) * 60
    }

    /// Progress after `elapsed` seconds of playback from this state.
    public func progress(after elapsed: TimeInterval) -> Double {
        guard playing, elapsed > 0 else { return progress }
        return min(1, progress + elapsed / duration)
    }

    public static func wordCount(_ s: String) -> Int {
        var n = 0, inWord = false
        for ch in s.unicodeScalars {
            let space = CharacterSet.whitespacesAndNewlines.contains(ch)
            if !space && !inWord { n += 1 }
            inWord = !space
        }
        return n
    }
}
