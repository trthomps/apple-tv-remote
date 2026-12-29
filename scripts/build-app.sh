#!/usr/bin/env bash
# Builds "TV Remote.app" into ./build. Needs Xcode 26 or later and xcodegen.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/TV Remote.app"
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
  -derivedDataPath build/DerivedData -destination 'generic/platform=macOS' ARCHS="$(uname -m)" -quiet build

rm -rf "$APP" build/AppIcon.iconset
# Moved, not copied: a second registered copy of the extension confuses Control Center.
mv build/DerivedData/Build/Products/Release/TVRemote.app "$APP"
"$APP/Contents/MacOS/TVRemote" --render-icon build/AppIcon.iconset
mkdir -p "$APP/Contents/Resources"
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
  --entitlements Controls/Controls.entitlements "$APP/Contents/PlugIns/TVRemoteControls.appex"
codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"
