#!/usr/bin/env bash
# 4K60 investigation matrix for polyptych. Round-robins across render targets so
# that machine-level drift (this is a fanless MacBook Air M2, and other work may
# be running) hits every configuration equally; every run is repeated and the
# reference config is re-measured at the end.
#
# usage: run-matrix.sh <peak|realtime|all>        results on stdout
#   BIN=/tmp/mpvbench  REPEAT=2  DUR=4 ./run-matrix.sh peak
#
# Geometry mirrors the real desk: 3 screens of 1080x1920 pt, bezel 0.05.
# Render targets:
#   1920x1080  the app's current hardcoded target (landscape 16:9)
#   3840x2160  4K landscape — 1:1 with a 4K source
#   2160x3840  4K portrait  — same pixel count as 3840x2160, different shape
set -u
BIN=${BIN:-/tmp/mpvbench}
C=${CLIPS:-/tmp/polyb}
GEO="3 1080 1920 0.05"
DUR=${DUR:-4}
REPEAT=${REPEAT:-2}
TARGETS=("1920 1080" "3840 2160" "2160 3840")
PEAK_SRCS=(4k24_h264 4k24_hevc 4k60_h264 4k60_hevc 1080p24_h264)
RT_SRCS=(4k24_h264 4k60_h264 4k60_hevc)

run() { # label then mpvbench args
  local label="$1"; shift
  echo
  echo "### $(date +%H:%M:%S) $label"
  "$BIN" "$@" 2>&1 | grep -E '^\[bench\] (TOTAL|memcpy .*(33177600|8294400|29859840))'
}

peak() {
  for rep in $(seq 1 "$REPEAT"); do
    for src in "${PEAK_SRCS[@]}"; do
      for t in "${TARGETS[@]}"; do
        # shellcheck disable=SC2086
        run "peak rep$rep target=$t src=$src fanout=on" "$C/$src.mp4" $t $GEO --untimed --duration "$DUR"
      done
    done
  done
}

isolate() {
  for t in "${TARGETS[@]}"; do
    # shellcheck disable=SC2086
    run "isolate target=$t src=4k24_h264 render-only(no fanout)" "$C/4k24_h264.mp4" $t $GEO --untimed --duration "$DUR" --no-fanout
    # shellcheck disable=SC2086
    run "isolate target=$t src=4k24_h264 fanout-only(pure copy)" "$C/4k24_h264.mp4" $t $GEO --fanout-only --duration 3
    # shellcheck disable=SC2086
    run "isolate target=$t src=4k24_h264 fanout=on+cgimage" "$C/4k24_h264.mp4" $t $GEO --untimed --duration "$DUR" --cgimage
    # shellcheck disable=SC2086
    run "isolate target=$t src=4k24_h264 fanout=on+reuse-buffers" "$C/4k24_h264.mp4" $t $GEO --untimed --duration "$DUR" --reuse
    # shellcheck disable=SC2086
    run "isolate target=$t src=4k24_h264 fanout=OFF+cgimage" "$C/4k24_h264.mp4" $t $GEO --untimed --duration "$DUR" --no-fanout --cgimage
  done
}

realtime() {
  for src in "${RT_SRCS[@]}"; do
    for t in "${TARGETS[@]}"; do
      # shellcheck disable=SC2086
      run "realtime target=$t src=$src (plays whole clip, mpv paces)" "$C/$src.mp4" $t $GEO
    done
  done
}

ref() {
  for i in 1 2; do
    # shellcheck disable=SC2086
    run "REFERENCE 1920x1080 4k24_h264 fanout=on (drift check #$i)" "$C/4k24_h264.mp4" ${TARGETS[0]} $GEO --untimed --duration "$DUR"
  done
}

case "${1:-all}" in
  peak) peak ;;
  isolate) isolate ;;
  realtime) realtime ;;
  ref) ref ;;
  all) ref; peak; isolate; realtime; ref ;;
  *) echo "usage: $0 <peak|isolate|realtime|ref|all>" >&2; exit 2 ;;
esac
