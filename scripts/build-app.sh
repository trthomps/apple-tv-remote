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
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/LICENSE "$APP/Contents/Resources/Sparkle-LICENSE.txt"

# Development builds don't update themselves. The UPDATE_ settings are for try-update.sh.
PLIST="$APP/Contents/Info.plist"
if [[ -n "${UPDATE_FEED:-}" ]]; then
  plutil -replace SUFeedURL -string "$UPDATE_FEED" "$PLIST"
  plutil -replace SUPublicEDKey -string "$UPDATE_KEY" "$PLIST"
  if [[ -n "${UPDATE_VERSION:-}" ]]; then
    for key in CFBundleVersion CFBundleShortVersionString; do plutil -replace $key -string "$UPDATE_VERSION" "$PLIST"; done
  fi
elif [[ "${1:-}" == "--dev" ]]; then
  plutil -remove SUFeedURL "$PLIST"
fi

# With the hardened runtime, an app without a real certificate can't load Sparkle.
OPTIONS=(--force "$TIMESTAMP" --sign "$SIGN_IDENTITY")
if [[ "$SIGN_IDENTITY" != "-" ]]; then OPTIONS+=(--options runtime); fi
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
rm -rf "$SPARKLE/XPCServices" "$SPARKLE/Versions/B/XPCServices"  # only sandboxed apps need them
codesign "${OPTIONS[@]}" "$SPARKLE/Versions/B/Autoupdate"
codesign "${OPTIONS[@]}" "$SPARKLE/Versions/B/Updater.app"
codesign "${OPTIONS[@]}" "$SPARKLE"
codesign "${OPTIONS[@]}" --entitlements Controls/Controls.entitlements "$APP/Contents/PlugIns/TVRemoteControls.appex"
codesign "${OPTIONS[@]}" --entitlements App/App.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP"
