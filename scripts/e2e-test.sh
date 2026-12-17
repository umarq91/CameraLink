#!/bin/zsh
# End-to-end test without an iPhone: runs camlink-sim (same server/encoder code as the iOS app) and the real
# CameraLink.app in --e2e-test mode, then verifies the recording with ffprobe.
#   scripts/e2e-test.sh [canvas: 9:16|4:5|16:9|21:9|2.39:1|W:H|1440] [seconds]
# Optional environment:
#   TIER=720|1080|1440|2160   resolution tier for ratio canvases (default 1080)
#   MOUNT=auto|upright|sideways|...   phone mount sent by the Mac (default auto)
#   SIM_ARGS="--held upright --turn-after 4"   how the simulated phone is held / when it turns
set -euo pipefail
cd "$(dirname "$0")/.."
CANVAS=${1:-9:16}; SECS=${2:-6}
OUT=$(mktemp -d)/e2e
mkdir -p "$OUT"
swift build -c release --product camlink-sim >/dev/null
scripts/build-mac-app.sh release >/dev/null 2>&1
SIM=$(swift build -c release --show-bin-path)/camlink-sim
"$SIM" --audio ${=SIM_ARGS:-} > "$OUT/sim.log" 2>&1 &
SIM_PID=$!
trap 'kill $SIM_PID 2>/dev/null || true' EXIT
sleep 1
build/CameraLink.app/Contents/MacOS/CameraLink --e2e-test "$SECS" --e2e-out "$OUT/report.json" --e2e-canvas "$CANVAS" --e2e-tier "${TIER:-1080}" --e2e-mount "${MOUNT:-auto}" \
  --e2e-phone-audio --e2e-dest "$OUT/rec" > "$OUT/app.log" 2>&1 || true
echo "--- report"; cat "$OUT/report.json"; echo
FILE=$(python3 -c "import json,sys;print(json.load(open('$OUT/report.json')).get('file',''))")
[[ -f "$FILE" ]] || { echo "FAIL: no recording"; cat "$OUT/sim.log"; exit 1; }
echo "--- ffprobe $FILE"
ffprobe -v error -show_entries stream=codec_type,codec_name,width,height,r_frame_rate,sample_rate,channels:stream_side_data=rotation:format=duration,format_name -of default=nw=1 "$FILE"
echo "--- sim log"; tail -8 "$OUT/sim.log"
echo "artifacts: $OUT"
