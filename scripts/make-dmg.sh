#!/usr/bin/env bash
# Builds build/TV-Remote-<version>.dmg for other people's Macs: signed with a Developer ID certificate and
# notarized by Apple, so that it opens without a warning. Needs, once:
#   - a "Developer ID Application" certificate (Xcode > Settings > Accounts > Manage Certificates)
#   - xcrun notarytool store-credentials tv-remote
# With --test it signs with whatever certificate there is and skips Apple, to try out the packaging.
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE="${NOTARY_PROFILE:-tv-remote}"
SUFFIX=""
if [[ "${1:-}" == "--test" ]]; then
  SUFFIX="-test"
else
  SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "error: no Developer ID Application certificate in the keychain; see the top of $0" >&2; exit 1
  fi
  export SIGN_IDENTITY
  # Before the build, so that it doesn't fail at the very end.
  xcrun notarytool history --keychain-profile "$PROFILE" > /dev/null || {
    echo "error: can't sign in to Apple's notary service with the profile \"$PROFILE\"; see the top of $0" >&2; exit 1
  }
fi

./scripts/build-app.sh --release
APP="build/TV Remote.app"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
DMG="build/TV-Remote-$VERSION$SUFFIX.dmg"
STAGE="$(mktemp -d build/dmg.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
# Moved, not copied: a second registered copy of the extension confuses Control Center.
mv "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "TV Remote" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
if [[ -n "$SUFFIX" ]]; then echo "Built $DMG, for testing only"; exit; fi

codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
RESULT="$(xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait --output-format json)"
if [[ "$(plutil -extract status raw - <<< "$RESULT")" != "Accepted" ]]; then
  echo "error: Apple didn't accept it. The reasons:" >&2
  xcrun notarytool log "$(plutil -extract id raw - <<< "$RESULT")" --keychain-profile "$PROFILE" >&2
  mv "$DMG" "${DMG%.dmg}-rejected.dmg"; exit 1
fi
xcrun stapler staple -q "$DMG"
spctl --assess --type open --context context:primary-signature "$DMG"
echo "Built $DMG, signed and notarized"
