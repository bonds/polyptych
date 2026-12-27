# polyptych 
paul-ip-tick | noun | a painting, typically an altarpiece, composed of multiple panels

Polyptych is a fullscreen video player and game relay that spans across
multiple displays. Compensates for DisplayLink USB adapter latency and monitor
bezels.

## Requirements

- **macOS 14 (Sonoma) or later.** The package targets macOS 14 and uses
  `NSApplication.activate()` and `NSApp.presentationOptions`.
- **Two or more displays.** It spans every connected display; with one
  display it simply plays fullscreen.

The nix package bundles the rest: **libmpv**, and **`yt-dlp`** / **`ffmpeg`**
(used to fetch YouTube streams and measure loudness). Building from source
outside nix instead needs mpv with libmpv, plus `yt-dlp` (and `ffmpeg` for
the extension watcher).

## Installation

### Nix flake

```bash
nix run github:bonds/polyptych -- <file>
```

Or add to your flake inputs and install the package:

```nix
{
  inputs = {
    polyptych.url = "github:bonds/polyptych";
  };
  # then add `inputs.polyptych.packages.${system}.default` to
  # environment.systemPackages or home.packages
}
```

### From source

Requires mpv with libmpv (nix or homebrew). The linker needs to find
`libmpv.2.dylib`, so point `LIBMPV_DIR` at a libmpv `lib` directory. With
nix, `nix develop` sets it for you:

```bash
nix develop
swift build -c release
cp .build/arm64-apple-macosx/release/polyptych polyptych.app/Contents/MacOS/
```

Without `nix develop`, set it explicitly, e.g.
`LIBMPV_DIR=$(nix build --print-out-paths 'nixpkgs#mpv')/lib swift build -c release`.

To build a signed local app bundle at `.build/polyptych.app` (recommended for
game mode so macOS TCC recognizes a stable identity), run:

```bash
./scripts/build-app.sh
```

It signs with `Apple Development: Scott Bonds (6ZGLS2ZS9U)` when available,
or ad-hoc otherwise; override with `CODESIGN_IDENTITY`.

## Usage

```
polyptych <file>                          # play local file
polyptych <url>                           # play network stream
polyptych --youtube <search terms>         # download + play YouTube 1080p
polyptych game [options] [-- <cmd> ...]    # span a game across all displays
```

Run `polyptych --help` for the video player usage, and `polyptych game --help`
for the game-relay options.

Configuration is stored in `~/.config/polyptych/config.json`.

## Game mode

`polyptych game` runs a temporary virtual display sized to the physical
display union, captures it with ScreenCaptureKit, and presents one borderless,
non-activating overlay slice per physical display. The game runs on the virtual
display; Cmd+Tab, Mission Control, Spaces, Spotlight, and the Dock continue to
work normally.

Without a command after `--`, polyptych uses its Don't Starve Together profile:
it finds `dst-controller-wrapper` and the Steam install, launches the game with
the relay environment and `-novsync`, and exits when the game quits. The
wrapper/SDL shim supplies the DST-specific window, input, and idle cursor
auto-hide hooks; the relay itself is game-agnostic.

```sh
# Default DST profile (the wrapper is found on PATH or in the Nix profile)
polyptych game

# Use a temporary DST config root instead of the real save/config directory
polyptych game \
  --dst-arg -persistent_storage_root --dst-arg /tmp/polyptych-dst-config

# Any other game/launcher: pass the command after `--`
polyptych game -- /path/to/game-wrapper --game-arg
```

Useful options (see `polyptych game --help` for the full list):

- `--render-scale <f>` — virtual display size relative to the physical union.
  Default `0.75` (2430×1440 for 3240×1920): full-resolution DST under Rosetta
  only holds ~30fps, while 75% holds ~44–54fps. Use `1.0` for maximum sharpness.
- `--side-1x` / `--no-side-1x` — switch DisplayLink side displays to a 1x mode
  for the run (default on; restored on exit).
- `--overlay-level floating` — default; keeps overlays below Spotlight.
- `--duration <seconds>` — auto-quit; 0 (default) waits for the game to exit.
- `--out <dir>` — relay logs (`relay.log`, `shim.log`), default
  `~/Library/Logs/polyptych-relay`.

### Permissions

Game mode needs **Screen Recording** (for the virtual-display capture) and, when
launching a game with a local server such as DST, **Local Network** access for
the `com.bonds.polyptych` app identity. Grant them once in System Settings →
Privacy & Security. Because game mode depends on TCC recognizing the app, use a
stably signed app bundle at a stable path; rebuilding an ad-hoc Nix bundle in a
new store path may cause macOS to ask again.

The Local Network prompt is triggered by DST's local server after launch, so it
can appear mid-run. While a system permission dialog is on screen the relay
hides its overlays and tells the shim to restore the cursor so the dialog can be
answered.

The DST input/cursor bridge lives in the dotfiles `dst-controller-wrapper` and
SDL shim. It reads the relay environment (`DST_SPAN_RELAY`,
`DST_SPAN_DISPLAY`, `DST_SPAN_INPUT_FIFO`, `DST_SDL_RECONNECT_LOG`), forwards
mouse input from the overlay FIFO into DST's foreground process, and receives an
overlay-visibility gate over the same FIFO. The shim owns idle cursor auto-hide
(`DST_CURSOR_IDLE_MS`, default 3000 ms; `0` disables) for both plain borderless
DST and the relay: it hides the pointer after mouse inactivity while DST is
active and overlays are shown, and shows it again on mouse activity, focus loss,
hidden overlays, or exit. Other games can use the generic `-- <command>` profile,
but only get click forwarding if they implement the same bridge.

### Known limitations

- Right-click is forwarded via Ctrl-click emulation; middle/other buttons and
  scroll wheel are not forwarded yet.
- DST caves worlds can rubber-band on macOS due to an upstream dedicated-server
  bug (Klei tracker r52719), independent of the relay. Worlds without caves do
  not hit it.
- On some launches DST becomes frontmost a few seconds before its window joins
  the virtual display's Space, so the menu bar can be briefly visible during
  loading.
- DisplayLink displays can re-enumerate mid-run; the relay detects the change
  and rebuilds overlays, reapplies side 1x modes, and restores modes by display
  identity on exit.

## Controls

| Key | Action |
|---|---|
| `Space` | Pause / resume |
| `←` `→` | Seek -5s / +5s |
| `↓` `↑` | Seek -60s / +60s |
| `[` `]` | Adjust audio delay -/+ 50ms |
| `{` `}` | Adjust frame delay -/+ 50ms |
| `q` / `Esc` | Quit (saves position for resume) |

The app pauses when you switch to another app and resumes when you come back.
Press `q` while the video is playing and play the same file again to resume
from where you left off.

## How it works

On macOS with "Displays have separate Spaces" enabled, a single window
cannot span multiple monitors. Polyptych works around this by creating one
borderless window per display and slicing the video to fit.

The video is decoded and rendered to an offscreen buffer via mpv's software
renderer (at 1920×1080), then each display's slice is composited via CALayer
and stretched to fill its window. DisplayLink USB adapters are detected by
refresh rate (120Hz native vs 60Hz USB), and per-screen frame delay keeps
video in sync across all displays.

Designed for 3 side-by-side portrait monitors. A portion of the video is
cropped at each bezel gap (default 7.5% per side) so the image stays
proportional across the physical gap between screens rather than appearing
stretched.

Game mode shares the same display layout and slice geometry, but uses a
different presentation backend: a temporary `CGVirtualDisplay` holds the game
window, ScreenCaptureKit captures it into IOSurfaces, and each overlay's CALayer
shows its slice directly (no CPU copy). Overlays are non-activating panels that
consume clicks and forward them through the input FIFO, and hide whenever the
game is not frontmost or its window is not on the active Space.

## Firefox extension

Adds a button to the YouTube player that launches the video in polyptych.

### Install

1. Build the signed `.xpi` (requires [Mozilla API credentials](https://addons.mozilla.org/en-US/developers/addon/api/key/)):
   ```bash
   cd extension/firefox
   source ~/.config/polyptych/.env   # sets AMO_JWT_ISSUER and AMO_JWT_SECRET
   nix run nixpkgs#web-ext -- sign --channel=unlisted --source-dir=.
   ```
2. In `about:addons` → gear icon → Install Add-on From File…, select the `.xpi`
3. **Enable both optional permissions** for `*://www.youtube.com` and `*://youtu.be`
4. **(Zen Browser)** Set "Run on sites with restrictions" to **Allow**
5. The 3-bar button appears next to YouTube's control bar

### Native messaging

The extension sends the video URL via `chrome.runtime.connectNative` to
`com.polyptych.youtube`, which writes it to `/tmp/polyptych-yt-request`.
A LaunchAgent watcher (`com.polyptych.watcher`) polls this file and launches
polyptych. The nix package installs both the native host and the LaunchAgent, and
bundles `yt-dlp`/`ffmpeg` (the LaunchAgent's `PATH` points at them).

## Debug mode

Run with `--debug` to see FPS, timing breakdown, and video properties:

```
polyptych --debug --youtube search terms
```

Example output:
```
[polyptych] 24fps hit:100% vfps:24 drops:0 | frame:18ms | 1920×1080
```

- **fps**: rendered frames per second (should match vfps at steady state)
- **hit**: % of render callbacks that produced a new frame
- **vfps**: video filter output frame rate (the video's native fps)
- **drops**: frames mpv has dropped (should be 0 at steady state)
- **frame**: total time per renderFrame() call

## License

MIT
