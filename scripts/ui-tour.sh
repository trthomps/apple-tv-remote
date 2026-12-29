#!/usr/bin/env bash
# Drives the development build through pairing and every control against fake-apple-tv, saving pictures and
# what the "TV" received to build/tour. Pairings stay in memory; your Keychain and settings aren't touched.
# Runs it all twice: the second time, the right mouse button plays a finger on a touch screen.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# == 0 ]]; then scripts/ui-tour.sh mouse; exec scripts/ui-tour.sh finger; fi
OUT="$PWD/build/tour"
BOTH=""
if [[ $1 == finger ]]; then
  OUT="$OUT-finger"; export TVREMOTE_DEBUG_FINGER=1
  # A finger ends a trackpad swipe and a long press by the mouse.
  BOTH=" touch:1 touch:3 touch:4 up select right"
fi
mkdir -p "$OUT"
swift build --product fake-apple-tv 2>&1 | tail -1
FAKE="$(swift build --show-bin-path)/fake-apple-tv"
rm -f "$OUT/stdin"; mkfifo "$OUT/stdin"
"$FAKE" 47990 < "$OUT/stdin" > "$OUT/tv.log" 2>&1 & TV=$!
exec 3> "$OUT/stdin"  # keeps the pipe open; the app writes to it
trap 'kill $TV 2>/dev/null; rm -f "$OUT/stdin"' EXIT
sleep 1
TVREMOTE_DEBUG_HOST=127.0.0.1:47990 TVREMOTE_DEBUG_TOUR="$OUT" "build/TV Remote Dev.app/Contents/MacOS/TVRemote" 2>"$OUT/app.err" > "$OUT/app.log" & APP=$!
( sleep 55; kill $APP 2>/dev/null ) & GUARD=$!
STATUS=0; wait $APP || STATUS=$?
kill $GUARD 2>/dev/null || true
EXPECTED="up down left right select menu playPause down select right touch:1 touch:3 touch:4 select$BOTH mute client:connected mute text:star:wars text:password skipped:to:10.0 siri:listens siri:answers siri:listens siri:answers siri:listens siri:answers siri:listens client:connected siri:listens siri:answers playPause client:connected playPause skipped:to:20.0 playPause touch:1 touch:3 touch:4 sleep"
ACTUAL="$(sed -n '/client connected/,$p' "$OUT/tv.log" | sed -E '1d; s/^touch ([0-9]).*/touch:\1/; s/^(siri answers) after [0-9]{2,} packets/\1/; s/: /:/; s/ $//; s/ /:/g' | uniq | xargs)"
if [[ $STATUS == 0 && "$ACTUAL" != "$EXPECTED" ]]; then
  printf 'MISMATCH\nexpected: %s\nactual:   %s\n' "$EXPECTED" "$ACTUAL"; STATUS=1
fi
[[ $STATUS == 0 ]] && echo "PASS ($1): the TV received every expected command"
echo "--- app"; cat "$OUT/app.log"; echo "--- TV"; cat "$OUT/tv.log"
exit $STATUS
