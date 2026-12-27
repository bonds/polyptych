#!/usr/bin/env bash
# Run the real polyptych app (locally built with the POLYPTYCH_RENDER_W/H env
# override) against a clip with all displays live, collect its --debug stats.
#
# usage: run-app.sh <clip> <renderW> <renderH> [seconds]
#   env: BIN, LIBMVP
set -u
CLIP=${1:?clip}
RW=${2:?renderW}
RH=${3:?renderH}
SECS=${4:-25}
BIN=${BIN:-/Users/scott/src/bonds/polyptych/.build/arm64-apple-macosx/release/polyptych}
LIBMVP=${LIBMVP:-/nix/store/03zfgn8fi73mrnr848y69vhb6nn04zwp-mpv-0.41.0/lib}
LOG=/tmp/polyptych.log             # main.swift redirects stderr here when not a tty
OUT=/tmp/polyb/app-${RW}x${RH}-$(basename "$CLIP" .mp4).log

rm -f "$LOG"
POLYPTYCH_RENDER_W=$RW POLYPTYCH_RENDER_H=$RH DYLD_LIBRARY_PATH=$LIBMVP \
  "$BIN" --debug "$CLIP" >/dev/null 2>&1 &
APP=$!
sleep "$SECS"
kill -INT "$APP" 2>/dev/null
sleep 2
kill -9 "$APP" 2>/dev/null
wait "$APP" 2>/dev/null
cp "$LOG" "$OUT" 2>/dev/null

echo "=== app render target ${RW}x${RH}, clip $(basename "$CLIP") (${SECS}s) ==="
grep -E 'window |fps hit' "$OUT" | tail -6
echo "--- summary over steady-state fps lines (skipping the first 3)"
grep 'fps hit' "$OUT" | tail -n +4 | perl -ne '
  if (/^\[polyptych\] (\d+)fps hit:(\d+)% vfps:\d+ drops:(\d+) \| frame:(\d+)ms/) {
    ($f,$h,$d,$m)=($1,$2,$3,$4); $n++;
    $minf=$f if $n==1 || $f<$minf; $maxf=$f if $n==1 || $f>$maxf; $s+=$f;
    $minh=$h if $n==1 || $h<$minh; $minm=$m if $n==1 || $m<$minm; $maxm=$m if $n==1 || $m>$maxm;
    $drops=$d;
  }
  END { printf "  samples=%d  fps min/avg/max = %d / %.1f / %d   hit%% min = %d   frame-ms min/max = %d/%d   drops(end) = %d\n", $n, $minf, $s/$n, $maxf, $minh, $minm, $maxm, $drops if $n; }'
