# Testing

## Automated (no iPhone needed)

```bash
swift test
```
25 tests in 7 suites:
- **WireTests:** every message round-trips; decoding across arbitrary chunk boundaries (1-byte and up); unknown types skipped; oversize frames rejected.
- **CanvasTests:** rotation, 9:16 passthrough, 4:5/1:1 crops, no upscaling, 4K→1440×2560 downscale.
- **ClockSyncTests:** offset and **40 ppm drift** tracked to < 3 ms under 0.5–8 ms random asymmetric jitter.
- **PairingTests:** QR URL round trip and validation.
- **MediaPipelineTests:** real hardware encode → wire → depacketize → passthrough record + hardware decode. Checks 1080×1920 HEVC with **identity transform**, duration, audio track, H.264 4:5 with pause/resume, GPU crop.
- **PrompterTests:** word count and duration, position only moves while playing, state and every phone command survive the wire, unknown commands are ignored, the script is withheld from the phone unless shown, and USB pairing / seek / phone-written scripts round-trip.
- **TransportTests:** TLS-PSK handshake and a 3 MB frame round trip; **a wrong key is rejected**; loopback plain listener; live query to this Mac's `usbmuxd`.

```bash
scripts/e2e-test.sh 9:16 6
```
This runs `camlink-sim` (same server/encoder/protocol code as the phone app) plus the **real CameraLink.app** in `--e2e-test` mode: connect → clock sync → decode/preview → record with pause/resume → MP4 remux. It then verifies the file with `ffprobe`. Canvas options: `9:16`, `4:5`, `16:9`, `1440`.

Last results (Apple Silicon, macOS 27, loopback):

| Canvas | Output | Codec | Duration (6 s run incl. 1 s pause) | Latency |
|---|---|---|---|---|
| 9:16 | 1080×1920 | HEVC + AAC 48 kHz | 6.07 s | ~16 ms |
| 4:5 | 1080×1350 | HEVC + AAC | ✓ | — |
| 1440 (4K sensor) | 1440×2560 | HEVC + AAC | ✓ | — |
| 16:9 | 1920×1080 | HEVC + AAC | ✓ | — |

No rotation side data in any file (true-pixel orientation).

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
- The OBS virtual camera: it builds and embeds, but activating it needs paid-team signing.
- Mac mic ↔ phone video sync over long takes. The estimator is unit-tested; it still needs a clap test on a 30+ minute take.
- The automatic Wi-Fi recovery after iOS kills the listener (−65569). The code path is in place, but the failure can't be triggered on demand.
- Skin smoothing at 4K / 60 fps on the phone.
