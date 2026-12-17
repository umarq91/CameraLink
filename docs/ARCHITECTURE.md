# Architecture

```
 iPhone (CameraLinkiOS)                                    Mac (CameraLinkMac)
 ┌──────────────────────────────────────┐                  ┌───────────────────────────────────────────────────────┐
 │ AVCaptureSession                     │                  │ ConnectionManager                                     │
 │  camera ─▶ VideoDataOutput           │                  │  USBMuxClient (/var/run/usbmuxd) ── USB tunnel        │
 │           rotation 90° = real        │                  │  BonjourBrowser (_camlink._tcp)  ── TLS-PSK           │
 │           portrait pixel buffers     │   one TCP        │  auto-reconnect, USB preferred                        │
 │  mic ─▶ AudioDataOutput (optional)   │   byte stream    │                                                       │
 │                                      │   (PROTOCOL.md)  │ ReceiverSession                                       │
 │ FrameTransformer (crop/scale, GPU)   │ ───────────────▶ │  ClockSync (ping/pong, drift fit, slewed offset)      │
 │  only when canvas ≠ rotated sensor   │  USB: usbmux     │  VideoDepacketizer → CMSampleBuffer (Mac clock)       │
 │ VideoEncoder (VT HEVC/H.264, HW,     │  Wi-Fi: TLS-PSK  │   ├─▶ VideoDecoder (HW) → BGRA                         │
 │  real-time, no B-frames, 1 s GOP)    │ ◀─────────────── │   │     ├─▶ PreviewRenderer (AVSampleBufferDisplayLayer)│
 │ SenderLink (hello, pong, backpressure│   config,        │   │     ├─▶ VirtualCameraFeeder ─▶ CMIO sink stream   │
 │  status 1 Hz)                        │   controls,      │   │     └─▶ FrameAnalyzer (exposure, face)            │
 │ CameraServer (loopback:47810 USB,    │   pings          │   └─▶ TakeRecorder → MovieRecorder (passthrough)      │
 │  :47811 TLS-PSK + Bonjour)           │                  │ AudioCapture (Mac/USB/BT mic, host clock) ─▶ recorder │
 │ Backup: MovieRecorder on phone       │                  │ OBSClient (obs-websocket v5) — wizard + record ctl    │
 └──────────────────────────────────────┘                  └──────────────────────────┬────────────────────────────┘
                                                                                      │ CMSimpleQueue
                                                           ┌──────────────────────────▼────────────────────────────┐
                                                           │ CameraLinkCameraExtension (CMIOExtension, sandboxed)  │
                                                           │  sink stream ─▶ source stream "CameraLink iPhone      │
                                                           │  Camera" (vertical + horizontal sizes up to 4K)       │
                                                           └──────────────────────────┬────────────────────────────┘
                                                                                      ▼
                                                                          OBS / Zoom / QuickTime (AVFoundation device)
```

## The video path, step by step

```mermaid
flowchart LR
    cam[Sensor frame<br/>e.g. 1920×1080] -->|connection rotates<br/>90° upright · 0° sideways| rot[Rotated buffer<br/>1080×1920 or 1920×1080]
    rot -->|same shape? passthrough<br/>otherwise centred GPU crop| canvas[Canvas-size frame]
    canvas -->|faces found & enabled| skin[SkinSmoother<br/>Core Image + Vision]
    canvas -->|otherwise| enc
    skin --> enc[VTCompressionSession<br/>HEVC / H.264, HW]
    enc --> pkt[Packetize<br/>AVCC NAL units]
    pkt -->|USB / TLS| mac[Mac: depacketize]
    mac --> rec[AVAssetWriter passthrough]
    mac --> dec[HW decode] --> prev[Preview / virtual camera / analysis]
```

### Skin smoothing (`Apps/iOS/SkinSmoother.swift`)

It runs on the final-size frame, just before encoding, and costs nothing when off or when there's no face.

1. **Find faces:** `VNDetectFaceRectanglesRequest` on a background queue, at most about 6 times a second. Boxes are eased toward each new detection, and the whole effect fades in and out, so nothing jumps.
2. **Smooth without blurring edges:** the frame is shrunk to about 270 px across, blurred slightly, then upsampled with `CIEdgePreserveUpsampleFilter` using the full-resolution frame as the guide. Low-contrast blemishes melt away, while real edges (jaw, nostrils, eyelids) stay put.
3. **Decide where:** a 32³ colour lookup table (`CIColorCubeWithColorSpace`) scores how skin-like each pixel is, in YCbCr with soft edges. It covers light to dark skin, and excludes dark detail (beard, brows, lashes) and blown highlights. That score is multiplied by feathered ellipses around each face, then by the user's strength.
4. **Blend:** `CIBlendWithMask(smoothed, original, mask)` is rendered into a pooled pixel buffer with the source's colour space and attachments.

On a synthetic test frame at the default strength, blemish contrast dropped by about a third, an 8 px hard edge kept 96% of its contrast, dark beard-like texture was untouched, and it took about 4 ms per 1080×1080 frame on an Apple Silicon GPU. A custom Metal CI kernel would be slightly faster, but it needs the separate Metal toolchain; built-in filters keep the build simple.

### Teleprompter (`PrompterController` on the Mac, `PrompterBand` on the phone)

```mermaid
sequenceDiagram
    participant Phone
    participant Mac as Mac (owns state)
    Mac->>Phone: prompter {progress 0.0, playing, 140 wpm}
    Note over Phone,Mac: both sides scroll on their own from that starting point
    Phone->>Mac: prompterCommand faster
    Mac->>Phone: prompter {progress 0.18, 150 wpm}
    Phone->>Mac: prompterSeek 0.40 (finger drag)
    Mac->>Phone: prompter {progress 0.40}
```

The Mac is the single source of truth, so the two screens can't disagree. The phone only shows the last state it received, moved forward by the time since then. While the finger is dragging, the phone shows its own position and holds it until the Mac's answer arrives, so the text never jumps back.

## Modules

| Module | Platform | Responsibility |
|---|---|---|
| `CameraLinkCore` | iOS + macOS | Wire framing, control messages, canvas geometry, clock-sync estimator, pairing, logging. Pure logic, fully unit-tested. |
| `CameraLinkMedia` | iOS + macOS | VideoToolbox encoder/decoder, packetizer/depacketizer, GPU crop/scale, passthrough `MovieRecorder`, audio utilities, test pattern. |
| `CameraLinkTransport` | iOS + macOS | `FramedConnection` (NWConnection), `CameraServer` (phone), `SenderLink` (phone protocol logic), `USBMuxClient`, `BonjourBrowser`, TLS-PSK parameters. |
| `CameraLinkMac` | macOS | SwiftUI app: connection management, receive session, preview, recording/takes, audio, presets, OBS, virtual-camera feeding. |
| `Apps/iOS` | iOS | Capture controller, pipeline, skin smoothing, SwiftUI camera UI, teleprompter band and script editor, QR pairing. |
| `Apps/CameraExtension` | macOS | CoreMediaIO camera extension. |
| `camlink-sim` | macOS | Protocol-exact test sender (same server/encoder code as the phone). |

## Key decisions

| Decision | Why |
|---|---|
| **Phone encodes, Mac remuxes (passthrough)** | One hardware encode at full quality. The recording is bit-for-bit the stream the phone produced: no generational loss, minimal CPU on the Mac. |
| **Physical rotation in the capture connection** | It produces real portrait buffers (1080×1920) for the encoder, OBS and the file. No `preferredTransform` games that some apps (and OBS) ignore. |
| **Crop before encode only when needed** | 9:16 from an upright phone and 16:9 from a sideways one are passthrough. Every other shape, custom ratios included, is a centred GPU crop. Never stretched, never upscaled (`CanvasGeometry`, tested). |
| **The phone decides the rotation, the Mac decides the shape** | The Mac sends a canvas (any even W×H) and a mount. With *Auto* the phone follows `AVCaptureDevice.RotationCoordinator`, waits 0.6 s so a phone being turned doesn't flap, and rebuilds the encoder at the new size. While the Mac says a take is recording, the rotation is held, so a file never changes size halfway through. The rule lives in `StreamConfig.resolvedRotation` and is shared by the phone and the test sender. |
| **TCP, not UDP/WebRTC** | Lossless delivery matters for recording. On USB and a good LAN, head-of-line blocking is negligible. Backpressure (drop to next keyframe past 1.5 s of backlog) bounds latency. No dependencies. |
| **usbmuxd** for USB | The only supported way to get a socket to an app over the cable. Our own client (~200 lines) instead of libimobiledevice/peertalk. |
| **TLS-PSK with QR-shared 256-bit key** | Network.framework-native encryption and authentication with no certificates. The QR code carries full-entropy key material. |
| **Ping/pong clock sync with drift regression + slewing** | Lets Mac-mic audio and phone video share one timeline over hour-long takes. |
| **Fragmented MOV always, MP4 by lossless remux** | Crash-safe recording (playable up to the last 2 s fragment) while still delivering upload-ready MP4. |
| **CMIO camera extension** for OBS | Apple's supported virtual-camera API. It works in OBS and every other camera app, and survives OBS updates. |
| **obs-websocket** for setup | It's built into OBS. The wizard asks OBS for the input kinds and device lists at runtime instead of hard-coding them. |
| **Swift 5 language mode** | AVFoundation/VideoToolbox callbacks aren't yet annotated for strict concurrency. Each type documents its queue confinement. |

## Threading

- Phone: `capture.session` queue (configuration), `capture.video` queue (pixel path: transform → encode), VideoToolbox output thread (packetize → send), `camlink.server` queue (network), main (UI, status).
- Mac: `camlink.session` queue (network receive, depacketize, decode submit, clock sync), `camlink.recorder` queue (all `AVAssetWriter` calls), `camlink.audio` queue (mic capture), `camlink.vcam` queue (CMIO enqueue), main (UI).

## Failure handling

| Failure | Behaviour |
|---|---|
| Cable pulled / Wi-Fi drop | 3 s receive watchdog → session closed → current recording segment finalized → reconnect with backoff (USB↔Wi-Fi fallback) → next keyframe opens "Take N part 2". |
| Camera switch / format change mid-take | Detected by format-description change → new segment (passthrough files can't change parameter sets). |
| App crash / power loss | Fragmented MOV is playable. The sidecar stays `recording` and is relabelled **RECOVERED** in Takes on next launch. |
| Link slower than bitrate | Phone drops frames until a keyframe once the backlog exceeds 1.5 s. The Mac shows the dropped count. The phone backup (if enabled) keeps everything. |
| iOS tears down the phone's listeners in the background (NWError −65569 *DefunctConnection*) | `CameraServer` rebuilds a failed listener with backoff (1 → 10 s) and rebuilds any listener that isn't ready when the app returns to the foreground. The user only sees an error if it keeps failing. |
| Phone plugged in but app closed | The Mac retries the USB tunnel every 2 s, but never at the cost of a connection that's already working (e.g. Wi-Fi). |
| Phone interruption (call, background, thermal) | Banner on the phone, status to the Mac. The capture session auto-resumes. At critical thermal state 60 → 30 fps. |
| OBS not reachable / extension missing | The wizard explains exactly which step is missing, listing the devices OBS actually sees. |
