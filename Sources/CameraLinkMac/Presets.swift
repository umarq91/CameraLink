import Foundation
import CameraLinkMedia

/// A saved recording configuration ("Instagram Reels", "Podcast", …).
struct RecordingPreset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var stream: StreamConfig
    var container: TakeRecorder.Container
    var audioInputID: String?     // nil = keep current
    var guide: FramingGuide
    var builtIn = false
}

enum FramingGuide: String, Codable, CaseIterable, Identifiable {
    case none, reels, tiktok, shorts, titleSafe, thirds, center
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: "None"
        case .reels: "Reels safe zone"
        case .tiktok: "TikTok safe zone"
        case .shorts: "Shorts safe zone"
        case .titleSafe: "Title safe (90%)"
        case .thirds: "Rule of thirds"
        case .center: "Center cross"
        }
    }
    /// UI-free area as fractions of the 9:16 frame (top, bottom, left, right) — where platform UI
    /// (captions, buttons, username) covers the video. Values from each platform's published safe zones,
    /// rounded; treat as guidance.
    var insets: (top: Double, bottom: Double, left: Double, right: Double)? {
        switch self {
        case .reels: (0.14, 0.35, 0.06, 0.06)   // 1080×1920: ~270 px top, ~670 px bottom
        case .tiktok: (0.08, 0.25, 0.06, 0.15)  // right column of action buttons
        case .shorts: (0.10, 0.25, 0.06, 0.13)
        case .titleSafe: (0.05, 0.05, 0.05, 0.05)   // broadcast title-safe: keep text inside the middle 90%
        default: nil
        }
    }
    /// Platform safe zones describe vertical apps; they mean nothing on a horizontal frame.
    var verticalOnly: Bool { self == .reels || self == .tiktok || self == .shorts }
}

enum PresetLibrary {
    static let builtIns: [RecordingPreset] = [
        RecordingPreset(name: "Instagram Reels", stream: StreamConfig(captureHeight: 1080, fps: 30, canvas: .portrait1080, codec: .hevc, bitrateKbps: 20_000),
                        container: .mp4, guide: .reels, builtIn: true),
        RecordingPreset(name: "TikTok", stream: StreamConfig(captureHeight: 1080, fps: 30, canvas: .portrait1080, codec: .h264, bitrateKbps: 16_000),
                        container: .mp4, guide: .tiktok, builtIn: true),
        RecordingPreset(name: "YouTube Shorts", stream: StreamConfig(captureHeight: 2160, fps: 30, canvas: .portrait1440, codec: .hevc, bitrateKbps: 35_000),
                        container: .mp4, guide: .shorts, builtIn: true),
        RecordingPreset(name: "YouTube Horizontal 4K", stream: StreamConfig(captureHeight: 2160, fps: 30, canvas: .landscape2160, codec: .hevc, bitrateKbps: 50_000),
                        container: .mov, guide: .thirds, builtIn: true),
        RecordingPreset(name: "Talking Head 4K Vertical", stream: StreamConfig(captureHeight: 2160, fps: 25, canvas: .portrait2160, codec: .hevc, bitrateKbps: 50_000),
                        container: .mov, guide: .thirds, builtIn: true),
        RecordingPreset(name: "Podcast 16:9", stream: StreamConfig(captureHeight: 1080, fps: 30, canvas: .landscape1080, codec: .hevc, bitrateKbps: 16_000),
                        container: .mov, guide: .thirds, builtIn: true),
        RecordingPreset(name: "Cinematic 2.39:1", stream: StreamConfig(captureHeight: 2160, fps: 24, canvas: Canvas.custom(w: 2.39, h: 1, tier: 2160)!, codec: .hevc, bitrateKbps: 50_000),
                        container: .mov, guide: .thirds, builtIn: true),
        RecordingPreset(name: "Tutorial / Feed 4:5", stream: StreamConfig(captureHeight: 1080, fps: 30, canvas: .feed4x5, codec: .hevc, bitrateKbps: 16_000),
                        container: .mp4, guide: .center, builtIn: true),
    ]

    static func load() -> [RecordingPreset] {
        guard let data = UserDefaults.standard.data(forKey: "userPresets"),
              let user = try? JSONDecoder().decode([RecordingPreset].self, from: data) else { return builtIns }
        return builtIns + user
    }

    static func saveUser(_ all: [RecordingPreset]) {
        let user = all.filter { !$0.builtIn }
        if let data = try? JSONEncoder().encode(user) { UserDefaults.standard.set(data, forKey: "userPresets") }
    }
}
