# CameraLink Wire Protocol (v1)

There's one bidirectional byte stream per session. The **iPhone is always the server** and the Mac connects to it. usbmuxd can only open host→device connections, so the Wi-Fi path does the same for symmetry.

| Transport | Phone listener | Security |
|---|---|---|
| USB (usbmuxd tunnel) | TCP `127.0.0.1:47810` (loopback only, so it's unreachable from the LAN) | Physical cable plus the iOS trust pairing |
| Wi-Fi | TCP `:47811`, Bonjour `_camlink._tcp` | TLS 1.2 PSK (`TLS_PSK_WITH_AES_128_GCM_SHA256`). The key comes from QR pairing. |

## Framing

Every message is:

```
+----------------+--------+------------------+
| length: u32 BE | type:u8| payload (len-1)  |
+----------------+--------+------------------+
```

`length` counts the type byte plus the payload. The maximum is 16 MiB; anything larger is a protocol error and the connection closes. All integers are big-endian. Timestamps are `i64` nanoseconds of the **sender's host clock** (`CMClockGetHostTimeClock`, the clock `AVCaptureSession` stamps samples with).

| Type | Name | Direction | Payload |
|---|---|---|---|
| `0x01` | control | both | UTF-8 JSON `ControlMessage` (see below) |
| `0x10` | videoFormat | phone→mac | `stream:u8 codec:u8(1=H.264,2=HEVC) width:u32 height:u32 count:u8 {len:u16 bytes}*` parameter sets (SPS/PPS, or VPS/SPS/PPS) |
| `0x11` | videoFrame | phone→mac | `stream:u8 flags:u8(bit0=keyframe) pts:i64 duration:i64` then AVCC data (4-byte length-prefixed NAL units, exactly as in the encoder's `CMBlockBuffer`) |
| `0x20` | audioFormat | phone→mac | `sampleRate:u32 channels:u8 bits:u8(16)` |
| `0x21` | audioPCM | phone→mac | `pts:i64` then interleaved signed 16-bit little-endian PCM |
| `0x30` | ping | mac→phone | `seq:u32 t0:i64` (Mac clock) |
| `0x31` | pong | phone→mac | `seq:u32 t0:i64 t1:i64` (t1 = phone clock at receipt) |

`videoFormat` is always sent before the first frame of a stream and again whenever the encoder's parameter sets change (camera switch, resolution change). The receiver rebuilds a `CMVideoFormatDescription` from it.

Stream `0` is the program stream: full quality, used for preview *and* passthrough recording. Stream `1` is reserved for an adaptive preview-only stream on weak Wi-Fi.

## Control messages (JSON)

Tagged by `"type"`. Unknown types are ignored, so newer peers stay compatible with older ones.

```jsonc
// phone→mac, first message after connect
{"type":"hello","hello":{"protocolVersion":1,"deviceName":"Omer's iPhone","model":"iPhone16,1",
  "systemVersion":"18.2","cameras":[{"id":"…","name":"Back Wide","position":"back","lens":"wide",
  "formats":[{"width":1920,"height":1080,"maxFPS":60,"hdr":true}],
  "minZoom":1,"maxZoom":10,"hasTorch":true,"manualFocus":true,"manualExposure":true,
  "minISO":32,"maxISO":3072,"minShutter":0.0001,"maxShutter":0.5}]}}

// mac→phone: desired stream configuration (idempotent; phone reconfigures)
{"type":"config","config":{"cameraID":"…","captureHeight":1080,"fps":30,
  "canvas":{"aspect":"9:16","width":1080,"height":1920,"rotation":90},"codec":"hevc","bitrateKbps":20000,
  "stabilization":"standard","hdr":false,"phoneAudio":false,"localBackup":false,
  "mount":"auto"}}                               // auto | upright | sideways | sidewaysFlipped | upsideDown

// a custom shape: the size is the truth, ratioLabel is only what the user typed
  "canvas":{"aspect":"custom","width":1920,"height":804,"rotation":0,"ratioLabel":"2.39:1"}

// mac→phone: a take started (countdown included) / stopped. While true the phone keeps its orientation.
{"type":"recording","active":true}

// mac→phone: camera controls (all fields optional; only the ones present are applied)
{"type":"control","control":{"zoom":2.0,"focus":{"mode":"locked","lensPosition":0.6},
  "exposure":{"mode":"custom","iso":200,"shutter":0.01},"exposureBias":-0.3,
  "whiteBalance":{"mode":"locked","temperature":5600,"tint":0},"torch":0.0,
  "skinSmoothing":0.4}}                          // 0 = off; applied on the phone before encoding

{"type":"requestKeyframe"}                       // mac→phone (e.g. on record start/resume)
{"type":"status","status":{"battery":0.82,"charging":true,"thermal":"nominal",
  "fps":30.0,"bitrateKbps":19800,"width":1080,"height":1920,"cameraID":"…",
  "backupRecording":false,
  "rotation":90,                                  // rotation the camera is using (0/90/180/270)
  "deviceRotation":0}}                            // how the phone is held right now; phone→mac every 1 s and on change
{"type":"error","error":{"code":"cameraUnavailable","message":"…"}}
```

### Orientation and shapes

- The Mac picks the **canvas** (any even width × height) and the **mount**. The phone picks the rotation:
  - a fixed mount always wins;
  - `auto` follows the phone's horizon-level angle (`AVCaptureDevice.RotationCoordinator`);
  - while a `recording` is active, `auto` keeps the rotation it had, so the frame size never changes mid-take.
- The rotated camera frame is then centre-cropped to the canvas shape and scaled down if needed, never up. The phone reports the result in `status.width/height` and `status.rotation`.
- **Compatibility.**
  - An older Mac sends no `mount`, so the phone uses `canvas.rotation` exactly as before.
  - An older phone ignores `mount` and `recording`.
  - An `aspect` value this build doesn't know decodes as `custom`, since the size still says the shape.

### Teleprompter

The Mac owns the teleprompter state. The phone draws its own copy and asks the Mac to change things.

```jsonc
// mac→phone: whenever anything changes (and once after every connect)
{"type":"prompter","prompter":{"text":"…","showOnPhone":true,"playing":true,"progress":0.42,
  "wordsPerMinute":140,"phoneFontSize":34,"mirrored":false,"scriptAvailable":true}}

// phone→mac: a button on the phone
{"type":"prompterCommand","command":"toggle"}
//   show | hide | toggle | restart | reset | toEnd | back | forward
//   slower | faster | textSmaller | textLarger

// phone→mac: the user dragged the text to a position (0…1); sent ~8×/s while dragging
{"type":"prompterSeek","position":0.37}

// phone→mac: a script written on the phone replaces the Mac's
{"type":"prompterText","text":"…"}
```

- `progress` is the position at the moment the message was sent. While `playing`, each side moves forward on its own at `wordsPerMinute`, so the Mac doesn't need to stream positions 30 times a second. Every change resets the starting point.
- **Privacy:** the script text only leaves the Mac while `showOnPhone` is on. Otherwise `text` is empty and `scriptAvailable` just tells the phone there is one, so its **Script** button can offer to show it.
- Unknown commands decode as "unknown" and are ignored, so older apps don't choke on newer buttons.

### Pairing over USB

```jsonc
// mac→phone, sent only on a USB connection
{"type":"pairOverUSB","pairing":{"macID":"…","macName":"Studio Mac","key":"<base64, 32 bytes>"}}
```

The cable is already trusted (the iOS *Trust this computer* prompt, plus a loopback-only listener), so the Mac uses it to give the phone its Wi-Fi key. The phone accepts this message **only** when the current connection is USB; over Wi-Fi it's ignored. That makes Wi-Fi a zero-step setup after one plug-in.

## Connection lifecycle

1. Mac connects (usbmux `Connect` to port 47810, or TLS to the Bonjour endpoint).
2. Phone sends `hello`. The Mac answers with `config`.
3. The phone (re)configures capture and sends `videoFormat` followed by `videoFrame`s, plus `status` every second.
4. The Mac sends `ping` every second. The phone answers `pong` straight away.
5. Disconnect: either side closes, or the Mac sees no data for 3 s. The Mac keeps its recording session open, marks a gap, and reconnects with exponential backoff (0.5 s → 4 s). After reconnecting, the Mac sends `requestKeyframe`, and the recorder starts a new segment file for the same take.

## Clock sync

For each pong received at Mac time `t3`:
`rtt = t3 − t0`, `offset = t1 − (t0 + t3)/2` (phone − mac).
The estimator keeps the last 64 samples. It runs a least-squares fit of `offset` against Mac time, weighted toward the lowest-round-trip quartile, so it tracks drift. A phone timestamp maps to Mac time as `mac = phone − offset(mac)`.

## Pairing (Wi-Fi)

The Mac shows a QR code `camlink://pair?id=<mac-uuid>&name=<urlenc name>&key=<base64url 32 bytes>`. The iPhone scans it with its own camera and stores `(id, key)` in its Keychain. The Mac also stores it in its Keychain. On connect, the Mac uses PSK identity = `id` and PSK = `key`. The phone's TLS listener loads every paired key. Unpaired Macs fail the TLS handshake.

The same record can also arrive as a `pairOverUSB` message (see above), so a QR scan is only needed when there's no cable.

The Mac remembers every iPhone it has connected to over Wi-Fi or USB. When one of them appears in Bonjour, the Mac connects without being asked. While it's still advertised, the Mac keeps retrying (with backoff) instead of giving up after a few attempts.
