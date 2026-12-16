# Feasibility Report — iPhone → Mac Pro Camera ("CameraLink")

Date: 2026-12-16. Environment checked on the development Mac:

| Item | Found |
|---|---|
| Mac | Apple Silicon (arm64), macOS 27.0 (26A428), SIP enabled |
| Toolchain | Command Line Tools only, Swift 6.4, macOS 27 SDK. **Full Xcode is not installed, so there is no iOS SDK.** |
| Signing | 1 identity: "Apple Development" (team DTH56BDHQV). No Developer ID identity. |
| Helpers | xcodegen, Homebrew, ffmpeg/ffprobe (used for verifying recordings) |
| OBS | OBS Studio 32.2.2. Its own virtual camera extension is waiting for user approval. obs-websocket v5 is configured but its server is **disabled**. |
| Other camera extensions | Iriun webcam extension (active) |

**What this means:** the macOS side (protocol, transport, recorder, UI, test sender) can be built and tested here today. The iOS app is written, but it can't be compiled until Xcode is installed. The camera extension (the OBS virtual camera) needs Xcode-managed signing with a provisioning profile that grants the System Extension capability.

---

## 1. Lowest-latency way to get iPhone video to macOS

An iPhone app **cannot** present itself as a USB Video Class (UVC) webcam. iOS gives apps no USB gadget API. The supported paths are:

| Path | How it works | Verdict |
|---|---|---|
| **usbmuxd tunnel (USB)** | macOS `usbmuxd` (`/var/run/usbmuxd`) multiplexes TCP over the Lightning/USB-C cable to any port an app is listening on. This is how Xcode, iproxy, peertalk, Camo and Iriun work. It needs the device to be "trusted" by the Mac. | **Chosen for USB.** Wired, stable, no Wi-Fi contention. We wrote our own usbmux client (around 200 lines, no dependency). |
| **Network.framework TCP over Wi-Fi + Bonjour** | The phone runs `NWListener` and advertises `_camlink._tcp`. The Mac browses and connects. | **Chosen for Wi-Fi.** |
| Continuity Camera | Apple's built-in feature. The iPhone shows up as an `AVCaptureDevice` on the Mac, and OBS can use it directly. | It works with no app, but other apps get almost no control over it: no lens/ISO/shutter control from the Mac, fixed formats, and no app pipeline. We document it as an alternative, not a foundation. |
| WebRTC / RTP over UDP | Lower head-of-line latency on lossy Wi-Fi | Possible later for a Wi-Fi preview channel. It would add a heavy dependency (libwebrtc) for a small gain on a LAN. |

**Encoding:** the hardware HEVC/H.264 encoder (VideoToolbox) on the phone, with low-latency settings (`RealTime`, no frame reordering, 1-second keyframe interval). The compressed NAL units go over a lightweight framed protocol. Expected glass-to-glass latency is about 60–120 ms over USB and 80–200 ms over good 5 GHz Wi-Fi. (These are estimates; they have to be measured on hardware.)

## 2. USB and Wi-Fi without compromising quality?

Yes. Both paths carry the **same byte stream**: one protocol, two transports. Quality is set by the encoder bitrate, not the transport.

- USB: practical throughput is far above any camera bitrate we need (4K HEVC at 50–100 Mbps fits).
- Wi-Fi: 1080×1920 HEVC at 15–30 Mbps is comfortable on 5/6 GHz. 4K needs strong Wi-Fi.
- Recording quality is protected in three layers:
  1. The Mac records the phone's encoded stream **as-is (passthrough remux, no re-encode)**.
  2. TCP is reliable: a congested link raises latency rather than corrupting frames.
  3. Optional **local backup on the iPhone** writes the very same encoded samples to a file on the phone. That costs no extra encoding.
- An adaptive *preview-only* sub-stream for weak Wi-Fi is designed into the protocol (stream ID 1) but not in the MVP.

## 3. Best way to expose the iPhone camera as an OBS source

| Option | Assessment |
|---|---|
| **CoreMediaIO Camera Extension (macOS 12.3+)** | **Chosen.** This is Apple's supported virtual-camera technology (OBS's own virtual camera uses it). It shows up in OBS (and Zoom, FaceTime, QuickTime) as a normal video capture device. It's a sandboxed system extension; the host app pushes frames into it through a *sink stream* (`CMIOStreamCopyBufferQueue` + `CMSimpleQueueEnqueue`, as Apple DTS recommends). |
| Syphon | OBS on macOS has a Syphon client source. It would work without a system extension, but it adds a third-party framework and isn't a "camera". Kept as a possible fallback for unsigned dev builds. |
| OBS plugin (C, libobs) | Most control, but it's tied to OBS versions and ABI, and needs per-release builds. Not justified when a camera extension works everywhere. |
| Browser source | Not suitable for a native camera feed (no supported way to get decoded frames in with low latency). |
| NDI | Needs the NDI SDK (proprietary licence) plus the DistroAV plugin in OBS. Unnecessary on the same machine. |
| obs-websocket v5 | **Used for control**, not video: setup wizard, scene creation, canvas size, start/stop recording. |

**Implications of the camera extension:**
- It must be embedded in the app at `Contents/Library/SystemExtensions/` and activated with `OSSystemExtensionRequest`. The app must run from `/Applications`.
- Entitlements: the app needs `com.apple.developer.system-extension.install`, and both targets need a shared App Group. This needs a **provisioning profile**, so a paid Apple Developer Program team (Xcode automatic signing creates it). A free personal team can't sign system extensions.
- Distribution outside the App Store needs **Developer ID** signing and notarization. (The Mac app also talks to `/var/run/usbmuxd`, which isn't allowed in the App Sandbox, so Developer ID distribution is the realistic path, the same as Camo/Iriun.)
- The user approves it once in *System Settings → General → Login Items & Extensions → Camera Extensions*.
- Works on Apple Silicon and macOS 13+. (We target macOS 15+ for the SwiftUI window APIs.)

## 4. Can OBS see a portrait virtual camera?

Yes, in principle. A camera extension advertises its own `CMIOExtensionStreamFormat` list, and portrait sizes (1080×1920, 1440×2560) are ordinary `CMVideoFormatDescription` dimensions. OBS's `mac-avcapture` source enumerates the device's formats and shows them as resolution choices. Then in OBS you set the canvas to 1080×1920 and the source fills it with no rotation.
**Status: needs verifying on this Mac** once the extension is signed. The obs-websocket wizard reads the actual input kind and settings from OBS at runtime (`GetInputKindList`, `GetInputPropertiesListPropertyItems`) instead of hard-coding them.

## 5. Genuine 9:16 recording

The difference matters:
- **Capture orientation:** we set `AVCaptureConnection.videoRotationAngle = 90` on the video data output. The capture pipeline **physically rotates the pixel buffers** (in hardware) to 1080×1920 or 2160×3840. That's real portrait pixels, not metadata.
- **Rotation metadata** (`preferredTransform`): avoided, because OBS and the virtual camera need real pixels.
- **Cropping:** only for formats narrower than the sensor-native portrait frame (4:5, 1:1). It's done before encoding with `VTPixelTransferSession` (scale/crop on the GPU), so the recorded file *is* 1080×1350, etc.
- **Output canvas:** the encoder's width and height. 1440×2560 comes from the 4K sensor mode (2160×3840 rotated), scaled down. It's never upscaled from 1080p.
- **"Record full frame, crop later":** set canvas = "Full sensor (portrait)" and the framing guide is only an overlay.

Result: the MP4/MOV is 1080×1920 with identity transform, ready for Reels with no edit.

## 6. 4K recording directly on the Mac?

Yes. 2160×3840 (portrait 4K) HEVC at 30 fps and about 50 Mbps is remuxed on the Mac without transcoding. USB is recommended for 4K; Wi-Fi needs strong 5/6 GHz signal. 4K60 is supported by recent iPhones, but heat (thermal throttling) during long sessions is the limit. The app watches `ProcessInfo.thermalState` and warns.

## 7. Syncing Mac-mic audio with iPhone video

- iPhone video timestamps are in the phone's host clock. Mac audio timestamps (`AVCaptureAudioDataOutput`) are in the Mac's host clock.
- An NTP-style **ping/pong** runs every second over the control channel. We keep the lowest-round-trip samples and fit **offset + drift** (linear regression). Two crystals can drift tens of ppm, which is about 100+ ms per hour if ignored.
- Each video frame is mapped into the Mac clock: `macTime = phoneTime + offset(t)`. Then video and audio are written on one Mac-clock timeline in the recording.
- A user A/V offset trim (±500 ms) is available for Bluetooth mic latency.
- Unit tests cover the estimator with synthetic drift and network jitter.

## 8. Platform limitations

**iOS**
- The camera only runs while the app is in the foreground. Locking the screen or switching apps stops capture. (iOS has no background camera access; multitasking camera access is reserved for iPad / specific entitlements.) We disable the idle timer and handle `AVCaptureSession` interruptions, then resume automatically.
- Wi-Fi needs the Local Network permission prompt (`NSLocalNetworkUsageDescription` + `NSBonjourServices`).
- USB needs a trusted pairing between the phone and the Mac (the Finder "Trust" prompt).
- Heat: 4K60 plus HEVC plus a lit screen will throttle eventually. Dimming the phone's preview helps.
- Incoming calls interrupt the audio session and may interrupt the camera.

**macOS**
- Camera extension signing (see 3). Without a paid team, OBS can still get the feed through window capture of our clean preview window (a documented fallback, lower quality) or Continuity Camera.
- usbmuxd access needs a non-sandboxed app, so Developer ID distribution (not the Mac App Store).
- Camera/microphone permissions (TCC) for the Mac mic.

**This machine right now:** no Xcode, so no iOS build and no system extension signing. Everything else builds with SwiftPM.
