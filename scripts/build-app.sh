#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CONFIG="${CONFIG:-release}"

if [[ -z "${LIBMPV_DIR:-}" ]] && command -v nix >/dev/null 2>&1; then
    LIBMPV_DIR="$(nix build --print-out-paths 'nixpkgs#mpv' --no-link 2>/dev/null)/lib"
fi

BUILD_ARGS=(-c "$CONFIG" --disable-sandbox)
if [[ -n "${LIBMPV_DIR:-}" ]]; then
    BUILD_ARGS+=(-Xlinker "-L${LIBMPV_DIR}")
fi

swift build "${BUILD_ARGS[@]}"

BIN="$(swift build -c "$CONFIG" --show-bin-path)/polyptych"
test -x "$BIN"

APP="$ROOT/.build/polyptych.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/polyptych"
cp "$ROOT/Sources/polyptych/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

IDENTITY="${CODESIGN_IDENTITY:-Apple Development: Scott Bonds (6ZGLS2ZS9U)}"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF "$IDENTITY"; then
    echo "Signing with: $IDENTITY"
    codesign --force --sign "$IDENTITY" --identifier com.bonds.polyptych "$APP"
else
    echo "Signing identity not found; ad-hoc signing instead" >&2
    codesign --force --sign - --identifier com.bonds.polyptych "$APP"
fi
codesign --verify --verbose=2 "$APP"

echo "Built: $APP"
