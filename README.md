<p align="center">
  <img src="docs/images/icon.png" width="128" alt="CameraLink icon">
</p>

<h1 align="center">CameraLink</h1>

<p align="center">
  <b>Your iPhone as a proper vertical camera for your Mac.</b><br>
  Record Reels-ready 9:16 video on the Mac, read your script while looking straight into the lens, and send the same feed to OBS.
</p>

<p align="center">
  <img src="docs/images/setup.svg" alt="iPhone on a tripod connected to a Mac over USB or Wi-Fi; the Mac records to a folder and feeds OBS" width="900">
</p>

---

## Why this exists

The iPhone has the best camera most of us own, and the Mac is where we edit, stream and record. But connecting the two for short-form video is awkward:

- Continuity Camera gives you a landscape webcam, not a 1080×1920 portrait recording.
- "Rotate it in post" means cropping a landscape frame and throwing most of the resolution away.
- Reading a script off the laptop means your eyes drift away from the lens, and viewers notice.

CameraLink is a small iPhone app and a Mac app that talk to each other directly. The phone captures **real portrait video** and encodes it in hardware. The Mac previews it, records it with whatever microphone you like, and can show your script on the phone right under the lens.

## What it does

### 📱 Real vertical video, horizontal too, or any shape you like
The camera turns the image before it's encoded, so a 9:16 recording really is 1080×1920 pixels (or 1440×2560 / 2160×3840 in 4K). There's no rotation flag in the file for some app to ignore, and nothing is stretched.

- **Vertical:** 9:16, 4:5, 3:4, 2:3, 1:1.
- **Horizontal:** 16:9, 4:3, 3:2, 5:4, 1.91:1, 21:9.
- **Custom:** type any ratio, like 2.39 : 1 for a cinema look or 9 : 19.5 for a phone-screen shape, and pick 720p up to 4K.
- **The phone follows how you hold it.** Turn it sideways for horizontal and the picture turns with it. During a take the orientation is locked, so a bump can't flip your file halfway through. If you hold it the wrong way for the shape you chose, both screens tell you.

### 🔌 Plug in, or go wireless
- **USB:** plug the phone in, open CameraLink, and it connects on its own. This has the lowest delay, about 90 ms on an iPhone 14 Pro Max.
- **Wi-Fi:** encrypted with a key that's shared once. Plugging in the cable once is enough to set it up. After that, the Mac finds the phone on the same network by itself. A QR code works too if you have no cable.
- If the link drops mid-take, the recording carries on as "part 2" when it comes back.

### 🎬 Recording that doesn't touch your quality
The iPhone's hardware HEVC/H.264 stream is written to disk exactly as it arrives (passthrough), so the file is as good as the phone made it. Takes go to `~/Movies/CameraLink/<date>/<project>/`, and you can change the folder from the bottom bar. Takes can be renamed, noted, trimmed losslessly and opened in Final Cut or CapCut.

### 🎙️ Any microphone, in sync
Use the Mac's mic, a USB interface, AirPods or the iPhone's own mic. The two clocks are kept in step continuously, including drift over long takes, so audio stays on the lips.

### 🎛️ Full camera control from the Mac
- Lens (0.5× / 1× / tele, front/back) and zoom.
- ISO and shutter, focus lock and distance.
- White balance presets and torch.
- Stabilization, HDR, frame rate, codec and bitrate.

The camera and mic pickers are in the toolbar.

### 📜 Teleprompter that sits under the lens
It's optional and stays off until you ask for it. Write or paste a script on the Mac or on the phone. It scrolls at the top of the phone screen, right below the front camera, so you read while looking into the lens.

<p align="center">
  <img src="docs/images/teleprompter.svg" alt="Phone screen with the script scrolling under the front camera, controls below it and a resize handle" width="640">
</p>

- Resize the script area with the handle, and change the text size on the phone.
- Reset, jump to the top or end, change the speed, or drag the text to scroll it by hand. The Mac and phone stay on the same line.
- The Mac has a big teleprompter window too (⌥⌘T), with mirror mode for beam-splitter rigs.
- It can start scrolling automatically when you hit record.

### ✨ Subtle skin smoothing
A light touch-up that's meant to go unnoticed:
- It only works inside detected faces, and only on skin-coloured pixels.
- It softens blemishes and uneven tone, and leaves eyes, brows, beard, lips, edges and pore texture alone.
- It runs on the phone, so it's in the preview, the recording and OBS.

Toggle it in **Camera → Look → Smooth skin**.

### 🧭 Creator tools
- Presets: Reels, TikTok, Shorts, YouTube 4K, Podcast and more.
- Platform safe-zone overlays and a grid.
- A face-framing assistant ("too much headroom") and exposure warnings.
- A countdown, and takes with notes.

### 🟣 OBS
A virtual camera (*CameraLink iPhone Camera*, with portrait formats), plus a setup wizard that talks to OBS over obs-websocket and builds a 1080×1920 scene for you.

> **Heads up:** the virtual camera is a macOS system extension, and Apple only lets paid Developer Program teams sign those. With a free Apple ID everything else works. For OBS, use window capture of the preview in the meantime.

## How it fits together

```mermaid
flowchart LR
    subgraph iPhone
        A[Camera<br/>rotated to portrait] --> B[Crop / scale<br/>only if needed]
        B --> S[Skin smoothing<br/>optional, faces only]
        S --> C[Hardware encoder<br/>HEVC / H.264]
        M[iPhone mic<br/>optional] --> L
        C --> L[Link<br/>USB or Wi-Fi + TLS]
    end
    L ==> R
    subgraph Mac
        R[Receiver<br/>clock sync] --> P[Preview]
        R --> W[Recorder<br/>passthrough MP4 / MOV]
        X[Mac / USB / Bluetooth mic] --> W
        R --> V[Virtual camera] --> O[OBS, Zoom…]
        T[Teleprompter] <-.script & position.-> L
    end
```

The phone is always the server, and the Mac connects to it: through Apple's `usbmuxd` over the cable, or via Bonjour on Wi-Fi. Both sides speak one small framed protocol, documented in [docs/PROTOCOL.md](docs/PROTOCOL.md). There are no third-party dependencies.

## Getting started

You'll need an Apple Silicon Mac on macOS 15 or later, an iPhone on iOS 17 or later, and Xcode with your Apple ID signed in.

```bash
brew install xcodegen
```
```bash
xcodegen generate && open CameraLink.xcodeproj
```

1. Set your **Signing → Team**, or change `DEVELOPMENT_TEAM` in `project.yml` and regenerate.
2. Run the **CameraLinkiOS** scheme on your iPhone. On a free team, trust the developer certificate on the phone under *Settings → General → VPN & Device Management*.
3. Build and open the Mac app:
   ```bash
   scripts/build-mac-app.sh && open build/CameraLink.app
   ```
4. Plug the phone in and open CameraLink on it.

The full walkthrough, including OBS and the virtual camera, is in **[docs/SETUP.md](docs/SETUP.md)**. Day-to-day use is in **[docs/USER-GUIDE.md](docs/USER-GUIDE.md)**.

## Project layout

```
Apps/iOS                     iPhone app: capture, pipeline, skin smoothing, teleprompter UI
Apps/macOS                   Mac app Info.plist, entitlements, icon
Apps/CameraExtension         CoreMediaIO virtual camera (for OBS)
Sources/CameraLinkCore       protocol, canvas geometry, clock sync, pairing, teleprompter state
Sources/CameraLinkMedia      VideoToolbox encode/decode, passthrough recorder, audio helpers
Sources/CameraLinkTransport  usbmuxd client, Bonjour, TLS-PSK, phone-side server
Sources/CameraLinkMac        the Mac app (SwiftUI)
Sources/camlink-sim          a test sender that speaks the protocol exactly like the phone
Tests/                       unit and pipeline tests
scripts/                     build, icon and end-to-end test scripts
docs/                        everything else
```

## Testing

```bash
swift test
```
```bash
scripts/e2e-test.sh 9:16 6
```

`swift test` runs 25 tests:
- protocol round trips, including the teleprompter and pairing messages;
- canvas maths and clock-sync drift tracking;
- TLS pairing, including rejecting a wrong key;
- a real hardware encode → wire → record → decode pipeline.

The end-to-end script drives the real Mac app against the simulated phone and checks the recorded file with `ffprobe`. [docs/TESTING.md](docs/TESTING.md) lists what's been verified on real hardware and what hasn't yet.

## Documentation

| Doc | What's inside |
|---|---|
| [SETUP.md](docs/SETUP.md) | Installing both apps, pairing, OBS, distribution |
| [USER-GUIDE.md](docs/USER-GUIDE.md) | Recording, teleprompter, skin smoothing, troubleshooting |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | Modules, threads, key decisions, failure handling |
| [PROTOCOL.md](docs/PROTOCOL.md) | The wire format and every control message |
| [FEASIBILITY.md](docs/FEASIBILITY.md) | Research: what iOS and macOS allow, and why this design |
| [DEVELOPMENT.md](docs/DEVELOPMENT.md) | Building, debugging, everyday commands |
| [TESTING.md](docs/TESTING.md) | Automated tests, manual test matrix, known gaps |

## Known limitations

- **The OBS virtual camera needs a paid Apple Developer team** to sign the system extension.
- **Locking the phone stops the camera.** That's an iOS rule for third-party apps. Use the app's **Screen off** button instead.
- **Wi-Fi needs the app open on the phone.** iOS shuts down network listeners of apps in the background. CameraLink restarts them as soon as you come back.
- **Skin smoothing hasn't been tested at 4K/60 fps on the phone.** It's light at 1080p30 (about 4 ms a frame on the Mac's GPU), but at 4K60 it might cost frames.
- **It's not on the Mac App Store,** because talking to `usbmuxd` isn't allowed inside the App Sandbox. Developer ID signing plus notarization is the way to ship it.
