# Developer Guide

## Layout
```
Package.swift                 shared SwiftPM package + Mac app + test sender
Sources/CameraLinkCore        protocol, geometry, clock sync, pairing (no AV dependencies beyond CoreMedia)
Sources/CameraLinkMedia       VideoToolbox / AVAssetWriter / audio helpers
Sources/CameraLinkTransport   Network.framework, usbmux, Bonjour, phone-side SenderLink
Sources/CameraLinkMac         macOS app (SwiftUI); builds with SwiftPM *and* Xcode
Sources/camlink-sim           test sender
Apps/iOS                      iPhone app (Xcode target)
Apps/CameraExtension          CMIO camera extension (Xcode target)
Apps/macOS                    Info.plist + entitlements for the Mac app
project.yml                   xcodegen spec → CameraLink.xcodeproj (generated, not committed)
scripts/                      build-mac-app.sh, e2e-test.sh, make-icon.swift (renders the app icon)
docs/                         FEASIBILITY, ARCHITECTURE, PROTOCOL, SETUP, TESTING
```

## Everyday commands
```bash
swift test
```
```bash
swift run camlink-sim --audio
```
```bash
scripts/build-mac-app.sh debug && open build/CameraLink.app
```
Then pick **Developer → Test sender (this Mac)** in the sidebar.

```bash
xcodegen generate
```

Logs: `log stream --predicate 'subsystem BEGINSWITH "app.camlink"' --level debug`

## Adding a control message
1. Add a case to `ControlMessage` (Core/Messages.swift) plus its encode/decode.
2. Older peers decode unknown types as `.unknown` and ignore them, so there's no version bump unless semantics change.
3. Handle it in `PhoneModel.handle` (iOS) and/or `ReceiverSession.handle` (Mac).
4. Add a round-trip case to `WireTests.samples` (or the round-trip test in `PrompterTests`).

## Conventions
- Each class that touches AV/Network objects states its queue in its doc comment. Keep it that way.
- No third-party dependencies. Everything is Apple frameworks.
- Don't put overlays into frames. Guides are SwiftUI layers over the preview, so the recording and the virtual camera stay clean.
- Never re-encode on the Mac in the recording path. If a feature seems to need it (burned-in text, etc.), do it as a separate export.

## Horizontal and custom shapes (2026-12-17)

Done:
- Core:
  - Shapes are listed for both orientations.
  - Custom ratios work through `Canvas.custom(w:h:tier:)`, and named shapes go through `Canvas.make(_:tier:)`.
  - `Mount` covers Auto plus four fixed mounts. `StreamConfig.mount` is new.
  - The `recording` message is new, and the status report gains `rotation` / `deviceRotation`.
  - `StreamConfig.resolvedRotation` holds the shared rule. All of it is unit-tested (31 tests).
- Phone:
  - Auto follows `AVCaptureDevice.RotationCoordinator` and holds the orientation during takes and backups.
  - The screen can turn to landscape, and the preview stays upright through the coordinator.
  - In landscape the script sits on the lens side.
  - The phone shows REC and a "turn the phone" hint.
- Mac:
  - The Format panel has orientation, shape, a custom ratio, resolution, exact pixels and the mount.
  - A toolbar menu holds the common shapes.
  - The preview shows a blue "held the wrong way" note.
  - There's a Title-safe guide; the platform safe zones are vertical-only.
  - A Cinematic 2.39:1 preset is added.
  - The OBS scene follows the canvas.
  - The virtual camera has more sizes.
- Fixes found along the way:
  - A late USB connect result could replace a device the user had just picked.
  - The Mac app only started once its main window appeared, so it could launch and never connect. The window now always opens at launch, and startup no longer waits for it.
- The e2e matrix passes: see TESTING.md.
- More fixes along the way:
  - A race could start an iPhone-mic take with no audio track.
  - The clock-sync test failed about 1 run in 4. Its random jitter is now seeded, and a 10-minute, 50-run offset test was added.

Still to do (needs the screen unlocked and someone holding the phone):
1. Check it on the iPhone: Auto mount upright and sideways (back and front camera), turning it mid-take, the landscape phone UI and the script position.
2. Look at the new Format panel and toolbar menu on the Mac.

## Roadmap

Already done since the first version: the teleprompter (phone and Mac), skin smoothing, pairing over USB, and self-healing Wi-Fi listeners.

Still to do:
- Adaptive preview-only sub-stream (stream 1) for weak Wi-Fi.
- Noise reduction (voice-processing I/O or `AUSoundIsolation`) as an optional recording-path effect.
- ProRes on iPhone 13 Pro+ (`AVCaptureMovieFileOutput` on the phone, transferred after the take; too high a bitrate for live transport).
- Syphon output as a no-extension fallback for OBS.
