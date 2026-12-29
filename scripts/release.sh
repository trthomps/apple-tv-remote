#!/usr/bin/env bash
# Publishes the version in project.yml on GitHub: the notarized DMG, the release notes in
# release-notes/<version>.md, and the feed (appcast.xml) in which installed copies look for updates.
# Needs what make-dmg.sh needs, the update signing key in the keychain (Sparkle's generate_keys) and gh.
# With --prepare it makes the files but publishes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "error: $1" >&2; exit 1; }

REPO="https://github.com/trthomps/apple-tv-remote"
TOOLS="build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
setting() { sed -nE "s/^ *$1: \"(.*)\"/\1/p" project.yml; }
VERSION="$(setting MARKETING_VERSION)"; BUILD="$(setting CURRENT_PROJECT_VERSION)"
NOTES="release-notes/$VERSION.md"

[[ -s "$NOTES" ]] || fail "write the release notes in $NOTES first"
KEY="$(plutil -extract SUPublicEDKey raw App/Info.plist 2>/dev/null)" || fail "App/Info.plist has no SUPublicEDKey, so nobody could install the update"
if [[ "${1:-}" != "--prepare" ]]; then
  git fetch --quiet --tags origin main
  [[ -z "$(git status --porcelain)" ]] || fail "commit your changes first"
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || fail "this isn't what's on GitHub's main branch"
fi
if git rev-parse -q --verify "refs/tags/v$VERSION" > /dev/null; then fail "v$VERSION is already out; raise MARKETING_VERSION in project.yml"; fi
# Updates go by the build number, not by the version that people see.
mkdir -p build
STATUS="$(curl -sSL -o build/published.xml -w '%{http_code}' "$REPO/releases/latest/download/appcast.xml")" || fail "couldn't read the published feed"
case "$STATUS" in
  200) LAST="$(grep -oE '<sparkle:version>[0-9]+' build/published.xml | grep -oE '[0-9]+' | sort -n | tail -1)" || fail "there's no version in the published feed; see build/published.xml"
       (( BUILD > LAST )) || fail "raise CURRENT_PROJECT_VERSION in project.yml above $LAST" ;;
  404) ;;  # no release with a feed yet
  *) fail "couldn't read the published feed (HTTP $STATUS)" ;;
esac

./scripts/make-dmg.sh
[[ "$("$TOOLS/generate_keys" -p)" == "$KEY" ]] || fail "the signing key in the keychain isn't the one in App/Info.plist"
FEED="build/release"
rm -rf "$FEED"; mkdir -p "$FEED"
cp "build/TV-Remote-$VERSION.dmg" "$FEED/"
cp "$NOTES" "$FEED/TV-Remote-$VERSION.md"
"$TOOLS/generate_appcast" --embed-release-notes --link "$REPO" --full-release-notes-url "$REPO/releases" \
  --download-url-prefix "$REPO/releases/download/v$VERSION/" "$FEED"
grep -q 'sparkle:edSignature' "$FEED/appcast.xml" || fail "the feed has no signature"
if [[ "${1:-}" == "--prepare" ]]; then echo "Made $FEED, published nothing"; exit; fi

gh release create "v$VERSION" "$FEED/TV-Remote-$VERSION.dmg" "$FEED/appcast.xml" --repo "$REPO" \
  --target "$(git rev-parse HEAD)" --title "TV Remote $VERSION" --notes-file "$NOTES"
