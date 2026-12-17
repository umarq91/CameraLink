# User Guide

This is the "I've installed it, now what?" guide. If you haven't installed the apps yet, start with [SETUP.md](SETUP.md).

- [A typical recording session](#a-typical-recording-session)
- [Connecting](#connecting)
- [The Mac window](#the-mac-window)
- [Recording and where files go](#recording-and-where-files-go)
- [Choosing the camera and microphone](#choosing-the-camera-and-microphone)
- [Teleprompter](#teleprompter)
- [Skin smoothing](#skin-smoothing)
- [Using it with OBS](#using-it-with-obs)
- [Troubleshooting](#troubleshooting)

---

## A typical recording session

```mermaid
flowchart TD
    A[Put the phone on a tripod<br/>open CameraLink] --> B{Cable?}
    B -- yes --> C[Plug in: connects on its own]
    B -- no --> D[Same Wi-Fi: connects on its own<br/>after you've paired once]
    C --> E[Pick a preset on the Mac<br/>e.g. Reels 9:16]
    D --> E
    E --> F[Pick camera + mic in the toolbar]
    F --> G[Optional: paste your script<br/>and show it on the phone]
    G --> H[Hit record ●]
    H --> I[Takes land in ~/Movies/CameraLink]
```

1. Open **CameraLink on the phone** first. The phone does the camera work, so it needs to be open (and unlocked) while you film.
2. Open **CameraLink on the Mac**. If the phone is plugged in, or is on the same Wi-Fi and has been paired before, it connects within a couple of seconds and the preview appears.
3. Choose a **preset** (Format tab), then the **camera and microphone** in the toolbar.
4. Press the big red button. Press it again to stop. That's a take.

## Connecting

### USB (best)

Plug the phone in and open the app on it. You don't have to click anything. A USB chip appears on the preview, and the phone shows **Live · USB**.

The first time you plug a particular iPhone into a particular Mac, the phone asks you to **Trust** the computer. Say yes, or the cable can't be used.

### Wi-Fi

Wi-Fi traffic is encrypted with a key the two apps share once. There are two ways to share it:

| Way | How |
|---|---|
| **Cable once (easiest)** | Plug in with USB once. The Mac quietly hands the phone its Wi-Fi key over the cable, and the phone briefly shows *"Wi-Fi ready — paired with …"*. From then on Wi-Fi just works. |
| **QR code** | On the Mac, click **Pair iPhone** (⌘K). On the phone, tap **Pair** and point the camera at the code. |

After that, whenever the phone shows up on the same network, the Mac connects by itself. You don't have to pair again for the same Wi-Fi or for a different one.

```mermaid
sequenceDiagram
    participant P as iPhone
    participant M as Mac
    Note over P,M: once
    M->>P: Wi-Fi key (over the cable, or via QR)
    P->>P: saves it in the Keychain
    Note over P,M: every time after
    P-->>M: "I'm here" (Bonjour on the local network)
    M->>P: encrypted connection using the shared key
    P->>M: video, audio, status
```

**Good to know:** iOS shuts down an app's network listener when the app goes to the background or the phone locks. CameraLink rebuilds it automatically when you come back to the app, and the Mac reconnects on its own. If you plug in a cable while on Wi-Fi, the Mac switches to USB without interrupting you.

## The Mac window

```
┌──────────────┬───────────────────────────────┬──────────────────┐
│ Devices      │   toolbar: camera · mic ·     │ Camera  Format   │
│  USB         │            preset · grid      │ Audio   Record   │
│  Wi-Fi       │                               │ Script  OBS      │
│              │        live 9:16 preview      │                  │
│ Takes        │      (safe zones, grid,       │  inspector for   │
│  Take 1      │       framing assistant)      │  the selected    │
│  Take 2      │                               │  tab             │
│              ├───────────────────────────────┤                  │
│              │ 00:00:00   ⏸  ●  ■   folder › │                  │
└──────────────┴───────────────────────────────┴──────────────────┘
```

- **Left:** devices to connect to, and your takes.
- **Middle:** the live preview, plus the recording bar along the bottom.
- **Right:** the inspector:
  - **Camera:** lens, zoom, exposure, focus, white balance, look, torch.
  - **Format:** presets, canvas (orientation, shape, resolution, phone mount), frame rate, codec, bitrate, guides.
  - **Audio:** microphone, level, A/V offset.
  - **Record:** folder, project, file format.
  - **Script:** the teleprompter.
  - **OBS:** the virtual camera and OBS setup.

## Recording and where files go

Takes are saved to:

```
~/Movies/CameraLink/<date>/<project>/<Project> Take N.mp4
```

- The **folder button** at the bottom right shows where takes are going right now. Click it to open the folder in Finder. Use the small arrow next to it to choose a different folder.
- Each take has a small `.camlink` file next to it with its notes and details.
- The file is the phone's own encoded stream, saved untouched, so there's no quality loss. Under the hood it's a fragmented MOV that's remuxed into MP4 when you stop. If the Mac crashes mid-take, the file is still playable up to the last couple of seconds, and the take shows up as **RECOVERED**.
- **If the link drops while recording,** the take continues as *Take N part 2* once the phone comes back.
- **Takes list:** click a take to play it, rename it, add notes, trim it (without re-encoding) or open it in Final Cut, CapCut or DaVinci Resolve.
- **Backup on the phone:** turn on *Also record on iPhone (backup)* in the Record tab to keep a copy on the phone. It appears in the Files app under *On My iPhone → CameraLink*.

## Vertical, horizontal and custom shapes

Everything about the shape of the video lives in **Format → Canvas**, and the most common shapes are also in the toolbar menu.

```
 Vertical                Horizontal               Custom
 ┌─────┐                ┌───────────────┐        ┌──────────────────────┐
 │     │  9:16          │               │ 16:9   │                      │ 2.39:1
 │     │  4:5 · 3:4     └───────────────┘        └──────────────────────┘
 │     │  2:3 · 1:1      4:3 · 3:2 · 5:4           any W : H you type
 └─────┘                 1.91:1 · 21:9
```

1. **Orientation:** pick *Vertical* or *Horizontal*. Switching turns the current shape: 9:16 becomes 16:9, 4:5 becomes 5:4, 2.39:1 becomes 1:2.39.
2. **Shape:** each one shows what it's usually for, such as *16:9 · YouTube* or *4:5 · Instagram feed*. Choose **Custom ratio…** to type your own. Decimals are fine. The ⇄ button swaps the two numbers.
3. **Resolution:** 720p, 1080p, 1440p or 4K. The menu shows the exact pixel size for the current shape. 21:9 at 1080p, for example, is 1920×822. 1440p and 4K switch the camera to its 4K mode automatically, so nothing is upscaled.
4. **Exact pixel size:** if a platform wants an exact size, type it here.

### Holding the phone

- **Phone mount → Auto** is the default. The phone works out how it's held and turns the picture to match. Hold it upright for vertical shapes and sideways for horizontal ones. The phone's own screen turns too, and the script moves to the end of the screen nearest the front camera.
- **The orientation is locked during a take,** from the countdown until you press stop. Turn the phone mid-take and the recording keeps its shape; it switches once the take ends. The Mac says so if you do.
- **Held the wrong way?** Say you chose 16:9 but the phone is upright. The picture still works, but most of the camera image is cropped away. A blue note on the Mac preview and on the phone tells you to turn it.
- **Fixed mounts** (*Upright*, *Sideways*, *Sideways, flipped*, *Upside down*) are for rigs where the phone can't tell how it's held, such as an overhead shot with the phone lying flat.

### Guides for wide video

The Reels, TikTok and Shorts safe zones only make sense for vertical video, so they're greyed out for horizontal shapes. **Title safe (90%)** works for any shape: keep text inside the dashed box and no TV or player will cut it off.

### OBS and the virtual camera

The OBS wizard builds a scene that matches your canvas: *CameraLink Vertical*, *CameraLink Horizontal* or *CameraLink Square*, sized to the canvas. The virtual camera offers common vertical and horizontal sizes up to 3840×2160. For an unusual custom shape, pick the closest size in OBS and the picture is letterboxed, never stretched.

## Choosing the camera and microphone

Both pickers are in the toolbar:

- **Camera:** every lens the phone has, front and back. The **Front / Back** and **0.5× · 1× · Tele** buttons in the Camera tab do the same thing.
- **Microphone:** any input the Mac sees (built-in, USB, Bluetooth), or **iPhone microphone** to record from the phone.

Mac mics and phone video are kept in sync automatically: the two clocks are compared every second, and slow drift is corrected. For Bluetooth mics, which add their own delay, the Audio tab has an **A/V offset** slider. Clap once on camera and line it up.

## Teleprompter

The teleprompter is **off by default** and only appears when you ask for it.

### Writing the script

- **On the Mac:** open the **Script** tab and type or paste. Drag the handle under the editor to make it taller, and use **A− / A+** for its text size. The ⤢ button opens a big separate editing window.
- **On the phone:** tap **Script** (or long-press it → *Edit Script*) to open a full-screen editor. It shows the word count and an estimated reading time. **Save & Show** sends it to the Mac and starts showing it. If the Mac isn't connected yet, the script is kept on the phone and sent when it connects.

### Reading from the phone

<p align="center"><img src="images/teleprompter.svg" width="600" alt="Teleprompter layout on the phone"></p>

Turn on **Show on iPhone** on the Mac, or tap **Script** on the phone. The text scrolls at the top of the screen, right under the front camera, so your eyes stay near the lens.

| Want to… | Do this |
|---|---|
| Play / pause | Tap the text, or ▶ |
| Scroll by hand | Drag the text up or down; the Mac follows |
| Start over for a new take | ↺ **Reset**: stops and goes back to the first line |
| Jump to the top / end | ⤒ / ⤓ |
| Faster / slower | 🐇 / 🐢 (10 words per minute each tap) |
| Bigger / smaller text | **A** / **A** (18–64 pt) |
| Make the script area bigger or smaller | Drag the handle under the controls; double-tap it to expand or restore |
| Edit | ✎ |
| Hide | ✕, or **Hide script** in the bottom bar |

### Reading from the Mac

**Open Teleprompter Window** (⌥⌘T) shows big scrolling text on the Mac screen:

| Key / gesture | Action |
|---|---|
| Space or click | Play / pause |
| Trackpad / mouse wheel, or drag | Scroll |
| ↑ / ↓ | Back / forward a few lines |
| Page Up / Page Down | Bigger jumps |
| Home / End | Top / end |
| ← / → | Slower / faster |
| R | Reset |

There's also **Mirror** (for a glass beam-splitter rig) and **Start scrolling when recording starts**.

Speed is in words per minute. The Mac keeps the position, and the phone works its own position out from it, so both screens stay on the same line.

## Skin smoothing

**Camera tab → Look → Smooth skin.** The **Amount** slider goes from *subtle* to *natural* to *soft*.

It's designed to be invisible to the viewer:

| It touches | It leaves alone |
|---|---|
| Skin inside detected faces | Everything outside a face |
| Blemishes, redness, uneven tone | Eyes, brows, lashes, beard, lips, hair |
| — | Real edges (jawline, nose) and fine pore texture |

It runs on the phone before the video is encoded, so the preview, recordings and OBS all get the same result. When nobody's in frame it switches itself off, and it fades in and out instead of popping. The Mac remembers your setting and re-applies it every time the phone connects.

## Using it with OBS

There are two options:

1. **Virtual camera (best):** Inspector → **OBS** → *Install virtual camera*, then approve it in *System Settings → General → Login Items & Extensions → Camera Extensions*. In OBS, add a **Video Capture Device → CameraLink iPhone Camera** at 1080×1920. This needs the Mac app signed by a paid Apple Developer team; see [SETUP.md](SETUP.md).
2. **Setup wizard:** enable OBS's WebSocket server (*Tools → WebSocket Server Settings*), then use **OBS setup wizard…** in the OBS tab. It sets the OBS canvas to 1080×1920 and builds a "CameraLink Vertical" scene for you.

## Troubleshooting

| Problem | Try this |
|---|---|
| Mac says **"Open CameraLink on your iPhone"** | The cable works, but the phone app isn't running. Open it and unlock the phone. |
| Wi-Fi shows **Connecting…** forever | Bring CameraLink to the front on the phone, which restarts its listener. If it still won't connect, plug in the cable once to refresh the pairing. |
| Phone shows a red **listener failed** banner | It retries on its own and only shows this if it keeps failing. Toggle Wi-Fi, or reopen the app. |
| Preview is fine but recording has no sound | Check the mic picker in the toolbar, and the level meter next to the record button. |
| Audio is slightly late with AirPods | Audio tab → **A/V offset**. Bluetooth adds delay. |
| Phone is getting hot | The status chip shows the thermal state. At *critical* it drops from 60 to 30 fps automatically. Lower the bitrate, or use 1080p instead of 4K. |
| Clicking a take did nothing / closed the app | Fixed in the current version. Update both apps. |
| Teleprompter text is too small or too large | **A / A** on the phone; **A− / A+** or the size slider on the Mac. |
