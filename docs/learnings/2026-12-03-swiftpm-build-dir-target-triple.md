# SwiftPM's build output directory depends on the toolchain, and its layout is not obvious

**Date:** 2026-12-03

## Symptom

Building polyptych through the flake on nixpkgs 26.11 failed in `installPhase`:

```
cp: cannot stat '.build/arm64-apple-macosx/release/polyptych': No such file or directory
```

The Swift compile itself succeeded — the log ends with `Build complete! (17.53 sec)`
— so nothing about the source was wrong.

## Caose

SwiftPM picks its output directory from the toolchain, and a local build and the
sandbox build disagree:

- local `nix develop` build → `.build/arm64-apple-macosx/release/polyptych`
- sandboxed build on nixpkgs 26.11 → `.build/out/Products/Release/polyptych`

The second is an Xcode-style layout (`out/Products/Release`), which the
derivation's hardcoded `arm64-apple-macosx/release` path never matched.

A second trap, hit while fixing this: a `find ... -path '*release*'` filter does
**not** match `out/Products/Release` — `find`'s `-path` is case-sensitive and the
Xcode layout capitalises the `R`. The probe printed `installPhase: using `
(empty) for exactly that reason.

## Fix / takeaway

Locate the binary instead of hardcoding a layout:

```nix
BIN="$(find .build -type f -name polyptych | head -n 1)"
echo "installPhase: using $BIN"
test -n "$BIN"
cp "$BIN" $out/Applications/polyptych.app/Contents/MacOS/polyptych
```

This is unambiguous because the sandbox never contains a pre-existing `.build/`
— it is gitignored and `src = self` — so exactly one file matches. Keep the
`echo` and the `test -n` guard: they turn a silent empty variable into a loud
failure that prints the path it looked for.

## Evidence

`nix build` in this repo with `--override-input nixpkgs github:NixOS/nixpkgs/nixos-26.11`,
2026-12-03. The same failure broke the dotfiles' `darwinConfigurations.accismus`
build, which is how it was found.
