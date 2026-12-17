# Setup & Installation

## Requirements
- Apple Silicon Mac, macOS 15+ (developed on macOS 27).
- iPhone with iOS 17+ (developed against an iPhone 14 Pro Max).
- Xcode 16+ (developed with Xcode 27.3), signed in with an Apple ID (Xcode → Settings → Accounts).
- For the OBS virtual camera: a **paid Apple Developer Program** team. Free personal teams can't sign system extensions. Everything else works with a free team.
- Optional: OBS Studio 28+ (developed with 32.2.2), Homebrew `xcodegen`.

## 1. Generate the Xcode project

```bash
brew install xcodegen
```
```bash
xcodegen generate
```
```bash
open CameraLink.xcodeproj
```

Set **Signing → Team** for the three targets (or change `DEVELOPMENT_TEAM` in `project.yml` and regenerate). If the bundle IDs `app.camlink.studio.*` are taken for your team, change them in `project.yml`. The extension ID must stay `<mac app id>.camera-extension`.

## 2. iPhone app

1. Connect the iPhone with a cable, unlock it, and tap **Trust** on the phone.
2. Turn on **Settings → Privacy & Security → Developer Mode** (iOS asks you to restart).
3. In Xcode select the **CameraLinkiOS** scheme and your iPhone, then Run.
4. Free team only: on the phone, go to **Settings → General → VPN & Device Management** and trust your developer certificate.
5. Allow Camera (and Local Network, for Wi-Fi) when prompted.

From the command line:
```bash
xcodebuild -project CameraLink.xcodeproj -scheme CameraLinkiOS -destination 'platform=iOS,name=<your iPhone>' -allowProvisioningUpdates build
```

## 3. Mac app

**With the virtual camera (recommended):** select the **CameraLinkMac** scheme → Product → Archive (or Run), copy `CameraLink.app` to **/Applications**, and launch it. Then go to Inspector → OBS → **Install virtual camera**, and approve it in **System Settings → General → Login Items & Extensions → Camera Extensions**.

**Without Xcode signing (no virtual camera):**
```bash
scripts/build-mac-app.sh
```
```bash
open build/CameraLink.app
```

## 4. Connect

- **USB:** plug in the phone and open CameraLink on it. The Mac app connects automatically. If you're on Wi-Fi at the time, it switches to USB once the cable link answers.
- **Wi-Fi:** easiest is to plug the iPhone in with a cable once — the Mac hands the phone its Wi-Fi key over the (already trusted) cable, so from then on Wi-Fi connects by itself whenever both are on the same network, no QR code needed. Without a cable: Mac → toolbar **Pair iPhone** (⌘K) shows a QR code; on the phone tap **Pair** and point the camera at it (or scan it with the system Camera app). Either way it's one time only: the Mac reconnects to known iPhones automatically when they appear, and the phone rebuilds its Wi-Fi listener when you come back to the app (iOS shuts it down in the background).

## Skin smoothing (optional)

Camera tab → **Look → Smooth skin**. It's subtle, face-only, and done on the phone. See [USER-GUIDE.md](USER-GUIDE.md#skin-smoothing).

## 5. OBS
1. In OBS: **Tools → WebSocket Server Settings → Enable WebSocket server**.
2. In CameraLink: Inspector → OBS → **OBS setup wizard…** → Connect → **Create vertical scene** (or *horizontal* / *square*, following your canvas).
   The wizard reads the port and password from OBS's own settings file. It sets the OBS canvas to your CameraLink canvas (e.g. 1080×1920 or 1920×1080), creates the scene "CameraLink Vertical" / "CameraLink Horizontal", adds the `CameraLink iPhone Camera` device, and fits it to the canvas.
3. Manual alternative: add **Video Capture Device → CameraLink iPhone Camera**, set its resolution to your canvas size, and set the canvas (Settings → Video) to match. A custom shape with no exact size in the list is letterboxed, never stretched.

## Recordings
Recordings are saved to `~/Movies/CameraLink/<date>/<project>/<Project> Take N.mp4` (the folder is configurable), each with a `.camlink` sidecar (metadata, notes). Phone backups are in the Files app → On My iPhone → CameraLink, or in Finder → iPhone → Files.

## Distribution
- Mac: Developer ID Application signing plus notarization (`xcodebuild archive` → `notarytool submit`). Not the Mac App Store: the app talks to `/var/run/usbmuxd`, which the App Sandbox forbids.
- iPhone: TestFlight / App Store (it uses only public APIs).

## Teleprompter (optional)

Off by default. Write the script in the Mac's **Script** tab or on the phone (**Script** → editor), then turn on **Show on iPhone**, or tap **Script** on the phone. The phone shows it right under the front camera, with controls to reset, jump, change speed and text size, and a handle to resize the area. You can also drag the text to scroll it. Full details are in [USER-GUIDE.md](USER-GUIDE.md#teleprompter).

## Where recordings go

The bottom bar of the Mac app shows the current folder (default `~/Movies/CameraLink/<date>/<project>`). Click it to open it in Finder; use the arrow next to it, or the Record tab, to choose another folder. The camera and microphone pickers are in the toolbar.
