#!/usr/bin/env bash
# Builds build/TV-Remote-<version>.dmg for other people's Macs: signed with a Developer ID certificate and
# with the app notarized by Apple, so that it opens without a warning. Needs a "Developer ID Application"
# certificate in the keychain, and an account of the same team in Xcode > Settings > Accounts.
# With --test it signs with whatever certificate there is and skips Apple, to try out the packaging.
set -euo pipefail
cd "$(dirname "$0")/.."

TEST=""; if [[ "${1:-}" == "--test" ]]; then TEST="-test"; fi
if [[ -z "$TEST" ]]; then
  # <hash> "Developer ID Application: <name> (<team>)"
  IDENTITY="$(security find-identity -v -p codesigning | grep -m1 'Developer ID Application' || true)"
  if [[ -z "$IDENTITY" ]]; then
    echo "error: no Developer ID Application certificate in the keychain; see the top of $0" >&2; exit 1
  fi
  SIGN_IDENTITY="$(awk '{print $2}' <<< "$IDENTITY")"; export SIGN_IDENTITY
  TEAM="$(sed -E 's/.*\(([A-Z0-9]+)\)"$/\1/' <<< "$IDENTITY")"
fi

./scripts/build-app.sh --release
APP="build/TV Remote.app"
value() { plutil -extract "$1" raw "$2"; }
VERSION="$(value CFBundleShortVersionString "$APP/Contents/Info.plist")"
DMG="build/TV-Remote-$VERSION$TEST.dmg"
WORK="$(mktemp -d build/dmg.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/image"

if [[ -n "$TEST" ]]; then
  # Moved, not copied: a second registered copy of the extension confuses Control Center.
  mv "$APP" "$WORK/image/"
else
  # Xcode only sends archives to Apple, so make the app look like one.
  ARCHIVE="$WORK/TV Remote.xcarchive"
  mkdir -p "$ARCHIVE/Products/Applications"
  cat > "$ARCHIVE/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>ArchiveVersion</key><integer>2</integer>
  <key>Name</key><string>TV Remote</string>
  <key>SchemeName</key><string>TVRemote</string>
  <key>CreationDate</key><date>$(date -u +%Y-%m-%dT%H:%M:%SZ)</date>
  <key>ApplicationProperties</key><dict>
    <key>ApplicationPath</key><string>Applications/TV Remote.app</string>
    <key>CFBundleIdentifier</key><string>$(value CFBundleIdentifier "$APP/Contents/Info.plist")</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$(value CFBundleVersion "$APP/Contents/Info.plist")</string>
    <key>SigningIdentity</key><string>Developer ID Application</string>
    <key>Team</key><string>$TEAM</string>
  </dict>
</dict></plist>
PLIST
  cat > "$WORK/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>$TEAM</string>
</dict></plist>
PLIST
  mv "$APP" "$ARCHIVE/Products/Applications/"
  LOG="build/notarize.log"
  echo "Sending the app to Apple…"
  if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$WORK/upload" -exportOptionsPlist "$WORK/export.plist" > "$LOG" 2>&1; then
    tail -20 "$LOG" >&2; echo "error: Xcode couldn't send it" >&2; exit 1
  fi
  # Usually takes a minute or two. Also attaches Apple's ticket to the app.
  for try in {1..60}; do
    if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$WORK/image" > "$LOG" 2>&1; then break; fi
    if ! grep -q "is processing" "$LOG" || [[ $try == 60 ]]; then
      tail -20 "$LOG" >&2; echo "error: Apple hasn't notarized it" >&2; exit 1
    fi
    sleep 15
  done
  xcrun stapler validate -q "$WORK/image/TV Remote.app"
fi

ln -s /Applications "$WORK/image/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "TV Remote" -srcfolder "$WORK/image" -fs HFS+ -format UDZO "$DMG"
if [[ -n "$TEST" ]]; then echo "Built $DMG, for testing only"; exit; fi
codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
echo "Built $DMG, with the app notarized"
