#!/usr/bin/env bash
# Builds "TV Remote.app" into ./build. Needs Xcode 26 or later and xcodegen.
# With --dev it builds "TV Remote Dev.app", which has its own bundle ID. Control Center gets confused
# by two copies of one app, so only the installed copy may have the real ID.
# With --release it builds for Intel Macs too, and with the signing timestamp that notarization needs.
set -euo pipefail
cd "$(dirname "$0")/.."

APP_ID="io.github.trthomps.tv-remote"
APP_NAME="TV Remote"
ARCHS="$(uname -m)"; TIMESTAMP="--timestamp=none"
if [[ "${1:-}" == "--release" ]]; then ARCHS="arm64 x86_64"; TIMESTAMP="--timestamp"; fi
if [[ "${1:-}" == "--dev" ]]; then APP_ID+=".dev"; APP_NAME+=" Dev"; fi
APP="build/$APP_NAME.app"
# Control Center only loads extensions from properly signed apps, and a stable identity keeps
# Keychain and Local Network permissions across rebuilds. Falls back to ad-hoc signing.
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk '/Developer ID Application|Apple Development/ {print $2; exit}')"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="-"
  echo "warning: no signing identity found, signing ad-hoc; the Control Center button may not appear" >&2
fi

xcodegen generate --quiet
xcodebuild -project TVRemote.xcodeproj -scheme TVRemote -configuration Release \
  -derivedDataPath build/DerivedData -destination 'generic/platform=macOS' ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO \
  APP_ID="$APP_ID" APP_NAME="$APP_NAME" -quiet build

rm -rf "$APP" build/AppIcon.iconset
# Moved, not copied: a second registered copy of the extension confuses Control Center.
mv build/DerivedData/Build/Products/Release/TVRemote.app "$APP"
"$APP/Contents/MacOS/TVRemote" --render-icon build/AppIcon.iconset
mkdir -p "$APP/Contents/Resources"
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" \
  --entitlements Controls/Controls.entitlements "$APP/Contents/PlugIns/TVRemoteControls.appex"
codesign --force --options runtime "$TIMESTAMP" --sign "$SIGN_IDENTITY" \
  --entitlements App/App.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"
