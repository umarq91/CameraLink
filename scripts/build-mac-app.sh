#!/bin/zsh
# Builds CameraLink.app from the SwiftPM target — works with Command Line Tools only (no Xcode).
# The camera extension is NOT included here: system extensions need Xcode-managed provisioning
# (see docs/SETUP.md). Use the Xcode project (project.yml) for the full app.
#
#   scripts/build-mac-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-release}
swift build -c "$CONFIG" --product CameraLinkMac
BIN=$(swift build -c "$CONFIG" --show-bin-path)/CameraLinkMac
APP=build/CameraLink.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CameraLink"
cp Apps/macOS/Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
sed -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/app.camlink.studio.mac/' -e 's/$(EXECUTABLE_NAME)/CameraLink/' Apps/macOS/Info.plist > "$APP/Contents/Info.plist"

# Sign with the first Apple Development identity if present (stable TCC permissions across rebuilds),
# otherwise ad-hoc.
# Use the certificate hash: names can be ambiguous when Xcode has issued more than one certificate.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ {print $2; exit}')
codesign --force --options runtime --entitlements Apps/macOS/CameraLink-SPM.entitlements --sign "${IDENTITY:--}" "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"
