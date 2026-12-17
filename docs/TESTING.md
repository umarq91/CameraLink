# Testing

## Automated (no iPhone needed)

```bash
swift test
```
32 tests in 8 suites:
- **WireTests:** every message round-trips; decoding across arbitrary chunk boundaries (1-byte and up); unknown types skipped; oversize frames rejected.
- **CanvasTests:** rotation, 9:16 passthrough, 4:5/1:1 crops, no upscaling, 4K→1440×2560 downscale.
- **ClockSyncTests:** with **40 ppm drift** and 0.5–8 ms random one-way delays, the offset stays within 3 ms, both after two minutes and at every ping over ten minutes for 50 different random runs. The measured worst case is about 1.8 ms. The random delays are seeded, so results repeat. The drift figure itself is noisy over a 64-sample window, about ±25 ppm at p90, but the offset, which is what A/V sync uses, stays accurate.
- **PairingTests:** QR URL round trip and validation.
- **MediaPipelineTests:** real hardware encode → wire → depacketize → passthrough record + hardware decode. Checks 1080×1920 HEVC with **identity transform**, duration, audio track, H.264 4:5 with pause/resume, GPU crop.
- **PrompterTests:** word count and duration, position only moves while playing, state and every phone command survive the wire, unknown commands are ignored, the script is withheld from the phone unless shown, and USB pairing / seek / phone-written scripts round-trip.
- **OrientationAndRatioTests:** every named shape fits its resolution tier (16:9 → 1920×1080, 21:9 → 1920×822, 4:3 → 1440×1080…); custom ratios (2.39:1 → 1920×804, 9:19.5 → 886×1920), snapping to named shapes and rejecting nonsense; 16:9 is passthrough from a sideways phone and a 32% crop from an upright one; mount → rotation rules; a take holds its rotation while fixed mounts still apply; old configs without `mount` / unknown shapes still decode.
- **TransportTests:** TLS-PSK handshake and a 3 MB frame round trip; **a wrong key is rejected**; loopback plain listener; live query to this Mac's `usbmuxd`.

```bash
scripts/e2e-test.sh 9:16 6
```
This runs `camlink-sim` (same server/encoder/protocol code as the phone app) plus the **real CameraLink.app** in `--e2e-test` mode: connect → clock sync → decode/preview → record with pause/resume → MP4 remux. It then verifies the file with `ffprobe`. Canvas: `1440` or any `W:H` (`9:16`, `16:9`, `2.39:1`…). Optional environment: `TIER=720|1080|1440|2160`, `MOUNT=auto|upright|sideways|…`, and `SIM_ARGS="--held upright|sideways --turn-after SECONDS"` to say how the simulated phone is held and when it turns.

Last results (Apple Silicon, macOS 27, loopback):

| Canvas | Output | Codec | Duration (6 s run incl. 1 s pause) | Latency |
|---|---|---|---|---|
| 9:16 | 1080×1920 | HEVC + AAC 48 kHz | 6.07 s | ~16 ms |
| 4:5 | 1080×1350 | HEVC + AAC | ✓ | — |
| 1440 (4K sensor) | 1440×2560 | HEVC + AAC | ✓ | — |
| 16:9 | 1920×1080 | HEVC + AAC | ✓ | — |

No rotation side data in any file (true-pixel orientation).

### Orientation and custom shapes (e2e, 2026-12-17)

Each run records a 6 s take (with a 1 s pause) and samples the stream size every 100 ms while recording.

| Scenario | Canvas | Phone held | Size during take | After the take | Mac warning |
|---|---|---|---|---|---|
| Vertical (regression) | 9:16 | auto → upright | 1080×1920 | same | — |
| Horizontal | 16:9 | auto → sideways | 1920×1080 | same | — |
| Custom cinema | 2.39:1 | auto → sideways | 1920×804 | same | — |
| 4K tier | 4:3 @ 2160 | auto → sideways | 2880×2160 (4K sensor) | same | — |
| Custom vertical | 9:19.5 | auto → upright | 886×1920 | same | — |
| Held the wrong way | 16:9 | upright | 1080×606 (32% of the picture) | same | "16:9 wants the phone sideways…" |
| Fixed mount mismatch | 9:16 | mount *Sideways* | 606×1080 | same | "Phone mount is Sideways, but 9:16 wants the phone upright…" |
| **Turned mid-take** | 16:9 | sideways, turned upright at 4 s | **1920×1080 only** (held) | switches to upright (1080×606) after stop | — |

Every file was HEVC at the expected size with no rotation flag, plus AAC audio from the (simulated) phone mic.

The first matrix run had one take with no audio track. The cause was a race when a take starts with the iPhone mic:
- The recorder cleared its audio format at the start of a take.
- It relearned the format only after a hop to the main thread.
- If the first keyframe arrived before that hop, the file was created without audio for the whole take.

**Fixed:** the take now starts with the phone's last known audio format, which is also updated directly on the media queue. After the fix, the mid-take turn test ran 8 times in a row and every file had audio. Later 9:16, 2.39:1 and 4:5 runs had it too.

## Manual test matrix (with an iPhone)

| Area | Steps | Pass criteria |
|---|---|---|
| USB connect | Plug in, open the phone app | Mac connects in < 3 s, chip shows "USB" |
| Wi-Fi pairing | ⌘K on the Mac, scan on the phone | Phone appears under Wi-Fi; connects; a wrong or unpaired Mac can't |
| USB↔Wi-Fi | Stream on Wi-Fi, plug in the cable | Switches to USB without user action |
| Disconnect while recording | Pull the cable mid-take, re-plug | Take continues as "part 2"; part 1 plays to the end |
| Portrait | Reels preset | Preview and file are 1080×1920; circles stay round; no rotation flag (`ffprobe`) |
| 4K | YouTube Shorts / Talking Head 4K presets | 1440×2560 / 2160×3840 files |
| Lenses | 0.5× / 1× / Tele, front/back | Switches; recording rolls a new segment |
| Manual controls | ISO/shutter, focus lock + distance, WB presets, torch | Visible effect; live values mirror in the inspector |
| Mac mic sync | Clap on camera, record 30+ minutes with the Mac mic | Clap aligned at start and end (≤ 1 frame); drift ppm shown in Audio panel |
| Bluetooth mic | Select AirPods; adjust A/V offset | Offset fixes latency |
| Phone mic | Select "iPhone microphone" | Audio recorded from the phone |
| Long take | 60 min HEVC 20 Mb/s over USB | No dropped-frame growth; thermal status shown |
| Interruptions | Incoming call, Control Center, lock | Banner on the phone; resumes automatically (lock stops capture — an iOS rule) |
| OBS | Wizard on a fresh OBS profile | Scene "CameraLink Vertical" 1080×1920 with a live iPhone feed |
| Backup | Enable "Also record on iPhone" | File in Files → CameraLink after stop |

## Verified on real hardware (iPhone 14 Pro Max, Apple Silicon Mac, macOS 27)

- **USB:** the phone app connects on its own over the cable. 1080×1920 at 30 fps, about 90–110 ms glass to glass.
- **Wi-Fi:** TLS-PSK connection live at about 92 ms.
- **Recording:** an 8 s take came out as 1080×1920 HEVC plus 48 kHz AAC with no rotation flag (checked with `ffprobe`).
- **Skin smoothing** running live on the front camera with no frame-rate loss at 1080p30.
- **Teleprompter:** written on the phone while offline and synced on connect; show/hide, text size, resize handle, reset/top/end and playback. Checked in the iOS Simulator against the real Mac app, using the same code as the phone.
- **Takes:** the player opens recorded takes. It used to crash inside SwiftUI's `VideoPlayer` and now uses `AVPlayerView`.

## Skin-smoothing measurement

A standalone harness runs `SkinSmoother` on a synthetic 1080×1080 skin frame with 40 red blemishes, a hard 8 px edge and a beard-like block:

| Strength | Blemish contrast | Hard edge | Beard texture (σ) | Time per frame |
|---|---|---|---|---|
| off | 46.3 | 134 | 10.0 | — |
| 0.3 | 35.0 | 130 | 10.0 | — |
| 0.4 (default) | 31.5 | 129 | 10.0 | ~4 ms |
| 0.8 | 17.6 | 123 | 10.0 | ~4 ms |

## Not yet verified on hardware
- **Horizontal / Auto mount on the real iPhone.** The new phone build is installed, but nobody has turned the phone yet: the rotation coordinator's angles (especially the front camera sideways), the landscape phone UI, and the script moving to the lens side.
- **The new Format panel and toolbar menu on screen.** They build and are wired up, but nobody has looked at them yet.
- The OBS virtual camera: it builds and embeds, but activating it needs paid-team signing.
- Mac mic ↔ phone video sync over long takes. The estimator is unit-tested; it still needs a clap test on a 30+ minute take.
- The automatic Wi-Fi recovery after iOS kills the listener (−65569). The code path is in place, but the failure can't be triggered on demand.
- Skin smoothing at 4K / 60 fps on the phone.
