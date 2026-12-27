# Can polyptych play 4K and hold 24 fps?

**Verdict: yes.** Measured on this Mac (Apple M2, 3 native 4K panels) with the real
app: a 4K H.264 47 Mbps clip and a 4K HEVC 34 Mbps clip both ran at a steady
**24 fps, 100 % render hit rate, 0 steady-state frame drops**. Peak throughput in
the same pipeline is 88–96 fps (H.264) / 71 fps (HEVC) — i.e. 3–4× headroom over
the 24 fps requirement.

Hardware: Apple M2 (10-core GPU, 8 CPU cores), 24 GiB RAM, macOS 15.8.1.
Displays: DELL S2725QS 2160×3840 @120 Hz + 2× DELL U2718Q 2160×3840 @60 Hz, all
rotated 90° ("UI looks like 1080×1920"), all natively connected (no DisplayLink).

---

## Part A — code facts

### One mpv instance for N displays (the critical architectural point)

`AppDelegate.swift:6` — a single controller:

```swift
private var mpvController: MPVController?
```

`AppDelegate.swift:153` — created once, before the per-display loop:

```swift
let mpv = MPVController(unionWidth: renderW, unionHeight: renderH)
```

`grep -rn "MPVController(" Sources/` returns exactly one hit (that line, plus
`MPVController.swift:45`'s internal `mpv_create()`). The per-display loop
(`AppDelegate.swift:162-184`) only creates `SpannedWindow`/`SliceView` objects
that *share* that controller. `renderFrame()` (`AppDelegate.swift:575`) renders
once and then fans out to slices.

**So decode/render cost is NOT multiplied by display count.** This is by far the
most important fact for the answer.

### Exact mpv options (`MPVController.swift:48-79`)

| option | value | line |
|---|---|---|
| `vo` | `libmpv` | 49 |
| `hwdec` | **`no`** (software decode) | 50 |
| `keepaspect` | `yes` | 48 |
| `video-sync` | **`audio`** | 56 |
| `cache`/`cache-secs` | `yes` / `60` | 65-74 |
| `demuxer-max-bytes` | `500M` | 67/73 |
| `demuxer-readahead-secs` | `60` | 68/72 |
| `cache-pause` | `yes` (local files) | 74 |
| `audio-buffer` | `0.05` | 55 |
| `pause` | `yes` (unpaused at PLAYBACK_RESTART) | 54 |

No `profile`, no `scale`/`dscale` filter override, no `interpolation`, no
`tscale`, no `display-fps`, no `audio-display`.

### Frame presentation: software render + per-display CPU copy (no zero-copy)

- `MPVController.swift:321-330` — render context created with
  `MPV_RENDER_API_TYPE_SW` (`"sw"`): a **software (CPU) renderer**, not
  OpenGL/Metal.
- `MPVController.swift:145-172` — `renderFrame()` calls
  `mpv_render_context_render()` into a BGRA software buffer of
  `renderWidth × renderHeight × 4`. Triple-buffered (`numBuffers = 3`,
  `MPVController.swift:21`, allocated at `:31-33`).
- `AppDelegate.swift:597-636` — for **every display, per frame**: `malloc` a
  fresh buffer (`:609`), row-by-row `memcpy` that display's slice out of the
  render buffer (`:611-615`), wrap it in a new `CGImage` (`:618-628`), then
  `sView.layer?.contents = cgImg` (`:633`). CALayer then GPU-composites and
  stretches the slice to whatever the panel is.

There is **no zero-copy path** — no IOSurface, no Metal texture, no shared
surface. Every frame it is: one big CPU render, then N CPU slice copies + N
CGImage allocations + N layer commits.

### Resolution-independent assumptions

`AppDelegate.swift:150-151` — the render target is **hardcoded 1920×1080**,
with the comment:

```swift
// Render at video-like resolution (1920x1080) instead of full union.
// SW renderer processes 2MP instead of 6MP per frame — much faster.
// GPU (CALayer) handles the final stretch to fill all displays.
let renderW = CInt(1920)
let renderH = CInt(1080)
```

`AppDelegate.swift:411-412` scales the union rect into that buffer
(`cachedSx`/`cachedSy`).

**Consequence:** a 4K source is decoded and then **downscaled to 1080p** by mpv
before any per-display work happens. Everything downstream — buffer size, slice
copies, CGImage size, layer commits — is byte-for-byte identical for a 1080p and
a 4K source. Source resolution therefore moves only mpv's decode+scale cost
inside `renderFrame()`; it does not touch the per-display fan-out at all.

The trade-off: 4K content is shown at ~1080p-level detail, stretched by the GPU
back up to the 2160×3840 panels. That is a *sharpness* loss, not a frame-rate cost.

Other notes:
- `Config.swift:4` default `bezelGaps = [0, 0]`; this machine's config has
  `[0.05, 0.07]`.
- `DisplayDetector.swift:13-17` classifies any screen with `maximumFramesPerSecond < 100`
  as "DisplayLink". On this desk that means the two 60 Hz DELLs are treated as
  DisplayLink and the 120 Hz one gets `frameDelay` + the subtitle overlay — a
  misnomer here, but harmless.

### Per-frame byte budget on this desk (3 × 1080×1920 pt panels)

- Render buffer: 1920×1080×4 = **8.29 MB/frame** → 199 MB/s at 24 fps (mpv writes this).
- Slice: 640 pt wide, minus 0.05 bezel crop → 576×1080×4 = **2.49 MB/display/frame**;
  ×3 displays = **7.46 MB/frame** → 179 MB/s of CPU memcpy (matches the harness).
- Total ~15.8 MB/frame, ~380 MB/s of memory traffic. Trivial for an M2.

---

## Part B — measurements

### Harness (reproduces the app's exact pipeline, headless)

`tools/investigation/mpvbench.c` — links the same libmpv, sets the identical
option set, creates the same `MPV_RENDER_API_TYPE_SW` context at 1920×1080,
renders BGRA frames, and performs the same per-display slice row-copies.
It opens no windows, so it measures the pipeline without any GUI confound.
(Only deviation: `aid=no`, since the test clips are silent.)

Real-time-paced run (mpv pacing the clip at its 24 fps; drops counted by mpv):

| source | fps achieved | drops |
|---|---|---|
| 1080p H.264 | 24.0 | 0 |
| 4K H.264 29 Mbps | 24.0 | 0 |
| 4K H.264 47 Mbps | 24.0 | 0 |
| 4K HEVC 34 Mbps | 23.9 | 0 |

Unbounded (`untimed=yes`) — peak throughput = headroom:

| source | peak fps | render-thread ms/frame | CPU (user) per 289 frames |
|---|---|---|---|
| 1080p H.264 | 300 | 3.1 ms | 3.5 s |
| 4K H.264 29 Mbps | 96 | 10.1 ms | 12.4 s |
| 4K H.264 47 Mbps | 88 | 10.7 ms | 14.7 s |
| 4K HEVC 34 Mbps | 71 | 13.0 ms | 14.8 s |

Against a 41.7 ms frame budget at 24 fps, the 4K render-thread cost is 10–13 ms
(~25–31 % of budget); decode is spread across cores (~4 cores busy). Copy work
measured 179 MB/s, ≈1.5 ms/frame for all three slices.

### Real app, all 3 displays live

`./result/bin/polyptych --debug <clip>` (nix build v0.11.4, windows on all three
2160×3840 panels), reading its own diagnostics:

| clip | app report |
|---|---|
| 4K H.264 47 Mbps | `24fps hit:100% vfps:24 drops:1 \| frame:32–38ms \| 1920×1080` |
| 4K HEVC 34 Mbps | `24fps hit:100% vfps:24 drops:1 \| frame:32–41ms \| 1920×1080` |
| 1080p H.264 | `24fps hit:100% vfps:24 drops:1 \| frame:22–53ms \| 1920×1080` |

All three held 24 fps with `hit:100%` (every render callback produced a new
frame) and `drops:1`, which is a single startup drop that stays at 1 for the whole
run — zero steady-state drops. `container-fps` 24.0, watchdog saw 23–24 fps.

Caveat on that metric: `frame:Xms` is the wall time of `renderFrame()`, which
**includes mpv's internal pacing wait** — my harness showed the render call
blocking to ~41.7 ms (= 1/24 s) when the pipeline is keeping up, and returning
early (with drops) when it is not. So `frame:ms` is not pure CPU cost, and its
spread across resolutions (1080p showing 53 ms, 4K showing 38 ms) is pacing
noise, not a resolution effect. The load-bearing numbers are
`fps == vfps` and `drops` staying flat.

---

## Part C — answer

**Yes, 4K works, and 24 fps is maintained**, on this M2 with the three native 4K
portrait displays. Measured headroom is 3–4× for H.264 and ~3× for HEVC.

The limiting factor is **software 4K decode + 4K→1080p swscale** (`hwdec=no`,
measured as the 10–13 ms/frame of render-thread work) — *not* the display count.
Because there is exactly one mpv instance and the render target is pinned at
1920×1080, additional displays cost only a ~0.5 ms slice copy each; the fan-out
is not the constraint.

What is *not* measured / assumed:
- More than 3 displays. The per-display cost is a 2.5 MB slice copy + a CGImage
  per frame (≈1.7 ms/display/frame here), so a 4th–6th 1080×1920-pt screen should
  be fine on this evidence, but I did not test it.
- Playback with a real audio track and the `loudnorm` filter chain (the test
  clips are silent; `a:-` in the logs). Audio + loudnorm is a small separate load
  on other cores; it did not participate in these numbers.
- Real 4K detail: the app shows 4K content at 1080p-level detail, upscaled.

If you ever do drop frames, in order of leverage:

1. **Do not** raise `renderW`/`renderH` (`AppDelegate.swift:150-151`). Going to
   3840×2160 would 4× the buffer (33 MB/frame, 796 MB/s) and the swscale cost,
   and would be the change that actually breaks 24 fps.
2. Remove the per-frame `malloc` at `AppDelegate.swift:609` (reuse pooled
   buffers) and build the CGImage via `CGDataProvider(dataInfo:...)` over the
   triple buffer instead of copying — saves the 7.5 MB/frame of slice memcpy.
3. If HEVC margin is ever a worry: those are the only realistic knobs short of a
   hardware-decode path, which this design deliberately avoids
   (see `docs/learnings/2026-06-21-m2-software-decode-faster.md`: `videotoolbox-copy`
   dropped to 7–9 fps because of the GPU→CPU copy into the SW renderer).
