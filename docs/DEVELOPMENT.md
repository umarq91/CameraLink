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

## Roadmap

Already done since the first version: the teleprompter (phone and Mac), skin smoothing, pairing over USB, and self-healing Wi-Fi listeners.

Still to do:
- Adaptive preview-only sub-stream (stream 1) for weak Wi-Fi.
- Noise reduction (voice-processing I/O or `AUSoundIsolation`) as an optional recording-path effect.
- ProRes on iPhone 13 Pro+ (`AVCaptureMovieFileOutput` on the phone, transferred after the take; too high a bitrate for live transport).
- Syphon output as a no-extension fallback for OBS.
