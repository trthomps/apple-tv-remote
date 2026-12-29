#!/usr/bin/env bash
# Lets you click through a real update: serves a "version 99" of the development build from this Mac and opens
# the current one. Uses a throwaway signing key. Ends when you quit the app that the update opened, or with ⌃C.
# With --tour the app clicks through it by itself, saving pictures to build/update.
set -euo pipefail
cd "$(dirname "$0")/.."
PORT=47995  # fake-apple-tv has 47990 and 47991
DIR="$PWD/build/update"
APP="$DIR/TV Remote Dev.app"
rm -rf "$DIR"; mkdir -p "$DIR/feed" "$DIR/new"

# Prints a new private key and its public key.
KEYS="$(swift - <<'SWIFT'
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
)"
PUBLIC="${KEYS#* }"
( umask 077; printf %s "${KEYS% *}" > "$DIR/key" )

# UPDATE_NOTES picks other release notes.
VERSION="$(sed -nE 's/^ *MARKETING_VERSION: "(.*)"/\1/p' project.yml)"
cp "${UPDATE_NOTES:-release-notes/$VERSION.md}" "$DIR/feed/TV-Remote-99.md"
UPDATE_FEED="http://localhost:$PORT/appcast.xml" UPDATE_KEY="$PUBLIC" UPDATE_VERSION=99 ./scripts/build-app.sh --dev
mv "build/TV Remote Dev.app" "$DIR/new/"
ditto -c -k --keepParent "$DIR/new/TV Remote Dev.app" "$DIR/feed/TV-Remote-99.zip"
rm -rf "$DIR/new"
UPDATE_FEED="http://localhost:$PORT/appcast.xml" UPDATE_KEY="$PUBLIC" ./scripts/build-app.sh --dev
mv "build/TV Remote Dev.app" "$APP"
build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast --ed-key-file "$DIR/key" \
  --embed-release-notes --download-url-prefix "http://localhost:$PORT/" "$DIR/feed"

python3 -m http.server "$PORT" --bind localhost --directory "$DIR/feed" 2> "$DIR/server.log" & SERVER=$!
DOMAIN="io.github.trthomps.tv-remote.dev"
forget() { for key in SUEnableAutomaticChecks SUAutomaticallyUpdate SULastCheckTime SUHasLaunchedBefore SUSkippedVersion; do defaults delete $DOMAIN $key 2>/dev/null || true; done; }
trap 'kill $SERVER 2>/dev/null; rm -f "$DIR/key"; forget' EXIT
forget
if [[ "${1:-}" == "--tour" ]]; then
  defaults write $DOMAIN SUHasLaunchedBefore -bool true  # it asks for permission the second time it's opened
  # Once with permission to check, to see that an update stays quiet when macOS started the app.
  defaults write $DOMAIN SUEnableAutomaticChecks -bool true
  TVREMOTE_DEBUG_UPDATE="$DIR" "$APP/Contents/MacOS/TVRemote" 2> "$DIR/app.err" || { echo "FAILED: the quiet start"; exit 1; }
  defaults delete $DOMAIN SUEnableAutomaticChecks; defaults delete $DOMAIN SULastCheckTime
  STATUS=0; TVREMOTE_DEBUG_UPDATE="$DIR" "$APP/Contents/MacOS/TVRemote" 2> "$DIR/app.err" || STATUS=$?
  for _ in {1..20}; do pgrep -f "$APP/Contents/MacOS/TVRemote" > /dev/null && break; sleep 0.5; done
  RELAUNCHED="$(pgrep -f "$APP/Contents/MacOS/TVRemote" || true)"
  VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
  AUTOMATIC="$(defaults read $DOMAIN SUAutomaticallyUpdate 2>/dev/null || true)"
  if [[ -n "$RELAUNCHED" ]]; then kill $RELAUNCHED; sleep 1; fi
  if [[ $STATUS == 0 && "$VERSION" == 99 && -n "$RELAUNCHED" && "$AUTOMATIC" == 1 ]] && codesign --verify --deep --strict "$APP"; then
    echo "PASS: the app replaced itself with version 99 and opened again"; exit
  fi
  echo "FAILED: status $STATUS, version $VERSION, relaunched: ${RELAUNCHED:-no}, automatic from now on: ${AUTOMATIC:-no}"; exit 1
fi
echo "In the remote, choose ⋯ > Check for Updates…"
"$APP/Contents/MacOS/TVRemote" || true
sleep 5
while pgrep -f "$APP/Contents/MacOS/TVRemote" > /dev/null; do sleep 1; done
echo "The app is now version $(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
