# Game relay needs a stable signed identity for Screen Recording

**Date:** 2026-12-27

## Symptom

A locally built `polyptych game` run failed with
`CGPreflightScreenCaptureAccess=false` and
`The user declined TCCs for application, window, display capture`.
The relay also could not configure display modes while the login session was
locked (`CGCompleteDisplayConfiguration` returned 1014 after a 10 second wait).

## Cause

Game mode adds TCC-gated APIs that the video player never used: Screen
Recording (ScreenCaptureKit), Local Network (DST's local server child
processes), and display configuration while the session is active. TCC grants
are attached to the app's signed identity. The Nix package builds
`polyptych.app` with an ad-hoc signature inside a content-addressed store path,
so every rebuild can look like a new app to TCC. A local `.build/polyptych.app`
signed with the Apple Development identity and a stable path keeps the grant.

## Fix / takeaway

- For game mode, use a stably signed app bundle (see `scripts/build-app.sh`)
  and grant Screen Recording and Local Network once in System Settings.
- `CGRequestScreenCaptureAccess()` returns false when the session is locked or
  nobody answers the prompt; it is not enough to trigger it from an accessory
  app during an unattended run.
- Do not run live relay tests while the login session is locked: display
  configuration fails and cleanup can leave a temporary virtual display behind
  until the session is unlocked.
- A consent dialog can lose key focus back to the game while remaining on
  screen. The relay must treat an on-screen `UserNotificationCenter` (and other
  system consent) window as a reason to keep overlays hidden, otherwise the
  fullscreen overlays can cover the dialog or leave it without a usable cursor.
  Local Network permission is triggered by DST's local server after launch, so
  it can arrive mid-run, not just at startup.
