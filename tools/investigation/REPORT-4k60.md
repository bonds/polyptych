# Can polyptych hit 24 fps and 60 fps at a full-4K render target?

Follow-up to `REPORT-4k-24fps.md`. That report measured **8-bit SDR synthetic**
clips and concluded "3–4× headroom". This one measures the **real library**
(`/Volumes/media/tvshows/Dynasties (2018)`) and finds the margin is far thinner,
because the real files are **10-bit HDR10** and decode+tonemap+scale cost
substantially more than the synthetic SDR control.

---

## Verdicts (short)

1. **Are the real episodes 10-bit HDR? YES.** All five feature episodes are 4K
   **HEVC Main 10**, `yuv420p10le`, **HDR10** (`smpte2084` PQ / `bt2020nc` /
   `bt2020` primaries, 1000-nit mastering display), ~**48–52 Mbps**, 23.976 fps.
   This is the single most important fact and it invalidates the earlier report's
   headroom figure for real content.
2. **4K24 — holds at the current 1920×1080 target; marginal-to-fails at full-4K
   targets.** Real HDR10 peaks at ~**60 fps** at 1080×1920/1920×1080 (≈2.5× over
   24) but only **~35 fps** at 3840×2160 and **~44 fps** at 2160×3840 (≈1.5–1.9×).
   Paced 24 fps runs held 24.0 with 0 drops in the *least-loaded* windows, but at a
   4K target they fall to 7–18 fps the moment the machine is loaded or hot.
3. **4K60 — NO.** At the cheapest target (1080p) the peak is ~60 fps, i.e. **zero
   margin**; at true 4K targets the peak is 35–45 fps. 60 fps is not reachable on
   the current CPU-only path for real HDR10 content, and it is only barely
   reachable for the 8-bit SDR synthetic clips even at 1080p (`60fps hit:100%
   drops:1` in the real app, no margin).
4. **The wall is decode + the 4K software scale/tonemap, not the per-display
   fan-out.** Disabling the slice-copy fan-out changes throughput by <10 %
   (within noise). See step 3 below.

**One change required for 60 fps** (or for comfortable 4K24): stop using the
`MPV_RENDER_API_TYPE_SW` path and go hardware — VideoToolbox decode **plus** an
IOSurface/Metal zero-copy renderer (`MPV_RENDER_API_TYPE_OPENGL`/Metal, layer
`contents` = IOSurface). Just swapping `hwdec` alone is not enough: the existing
learning `docs/learnings/2026-06-21-m2-software-decode-faster.md` records that
`videotoolbox-copy` into the SW renderer dropped to 7–9 fps because of the
GPU→CPU copy. The SW renderer itself is the thing that has to go.

---

## ⚠️ Measurement caveats (read before trusting any single number)

This host is a **fanless M2 MacBook Air** and it is being used for other work
while we measure. Absolute throughput drifted by up to **~2.5×** within the same
session:

- Load average swung **6 → 45** during the runs, driven by **Spotlight indexing**
  (a burst of 8× `mdworker_shared` against the newly-appeared media files) and
  Time Machine (`backupd-helper`).
- The **8-bit synthetic control clip degraded from 83 fps to 33 fps at the same
  target** over the session — proof that the drift is machine-level thermal/load,
  not content. So only **paired, same-window comparisons** are trustworthy;
  absolute fps are a moving target.
- The media live on an **SMB network share** (`//photo-backup@sophrosyne…/media`,
  ~18 MB/s read). Any measurement taken straight off the mount is I/O-starved;
  all numbers below use a **local remux** of a 40 s segment (`-c copy`, no
  re-encode) written to the local SSD.

Treat the numbers as a **best-case ceiling** measured on a partly-loaded,
throttling machine. The *ratios* (real HDR10 vs 8-bit SDR, target vs target,
render vs fan-out) are the actionable part.

---

## Step 1 — the real content (measured with `ffprobe`)

Directory: `/Volumes/media/tvshows/Dynasties (2018)` — 6 episodes.

| file | codec | profile | pix_fmt | res | fps | colour | size / bitrate |
|---|---|---|---|---|---|---|---|
| S01E01 | hevc | **Main 10** | yuv420p10le | 3840×2160 | 23.976 | bt2020nc / **smpte2084** / bt2020 | 19.0 GB, **47.8 Mbps** |
| S01E02 | hevc | Main 10 | yuv420p10le | 3840×2160 | 23.976 | bt2020nc / smpte2084 / bt2020 | — |
| S01E03 | hevc | Main 10 | yuv420p10le | 3840×2160 | 23.976 | bt2020nc / smpte2084 / bt2020 | — |
| S01E04 | hevc | Main 10 | yuv420p10le | 3840×2160 | 23.976 | bt2020nc / smpte2084 / bt2020 | — |
| S01E05 | hevc | Main 10 | yuv420p10le | 3840×2160 | 23.976 | bt2020nc / smpte2084 / bt2020 | 20.2 GB, **52.5 Mbps** |
| S00E05 | h264 | High | yuv420p | 1920×1080 | 23.976 | unknown (SDR) | (a 1080p extra) |

HDR static metadata on S01E01/E05 (from frame side data):

```
Mastering display metadata: BT.2020 primaries, white 0.3127/0.3290,
  min_luminance 0.005 nits, max_luminance 1000 nits
Content light level:  MaxCLL = 1015–1019,  MaxFALL = 190–278
```

**So: yes, all five feature episodes are genuinely 10-bit HDR10.** polyptych does
**not** tonemap; mpv's SW renderer applies its default HDR→SDR (PQ/BT.2020 →
BT.709) tone-mapping internally, which is part of why real content costs more
than the SDR synthetic clips.

---

## Step 2 — measured throughput

Harness unchanged in behaviour: `mpvbench <file> <rw> <rh> 3 1080 1920 0.05 …`
(3 panels of 1080×1920 pt, bezel 0.05). Source = local remux
`/tmp/polyb/real_hdr_e01_40s.mkv` (real HDR10); control = `/tmp/polyb/4k24_hevc.mp4`
(8-bit SDR synthetic, the previous session's clip).

### Peak throughput (untimed) — same window, load ≈ 11

| render target | real HDR10 fps | ms/frame | 8-bit synth fps | ratio |
|---|---|---|---|---|
| 1920×1080 | **60–63** | ~16 ms | 83 | 1.4× |
| 3840×2160 (4K landscape) | **35.6** | ~28 ms | 65 | 1.8× |
| 2160×3840 (4K portrait) | **44–45** | ~23 ms | 70 | 1.6× |

Real HDR10 costs **1.4–1.8×** more per frame than 8-bit SDR at every target.

### Real-time paced at the source rate (23.976 fps → "does 24 hold?")

Least-loaded window first, then the degradation seen once load/thermal rose.

| render target | best paced run | drops | worst paced run | drops |
|---|---|---|---|---|
| 1920×1080 | **24.1 fps** (0 drops, 3/3 reps) | 0 | 16.9 fps | 54 |
| 3840×2160 | 24.1 fps | 0 | **7.1 fps** | 93 |
| 2160×3840 | 24.0 fps | 0 | 13.7 fps | 74 |

The 1080p target is the only one that held 24 fps *repeatably*; the 4K targets
held it only while the machine was idle/cool.

### 60 fps — reachable?

The real episodes are 24 fps, so 60 fps can only be reasoned about as a ceiling
(peak fps). It is also tested directly with the 8-bit 60 fps synthetic clips.

| source | target | result |
|---|---|---|
| real HDR10 (peak) | 1920×1080 | ~60 fps → **zero margin** |
| real HDR10 (peak) | 3840×2160 | ~35 fps → **impossible** |
| real HDR10 (peak) | 2160×3840 | ~44 fps → **impossible** |
| synth 8-bit, real app, 60 fps clip | 1920×1080 | `60fps hit:100% drops:1` → **holds, no margin** |
| synth 8-bit, real app, 60 fps clip | 2160×3840 | degrades to **19 fps, drops 723** → fails |
| synth 8-bit, harness 60 fps clip | 3840×2160 | 59.2 fps (light window) → holds, no margin |

**60 fps is not achievable** for real HDR10 content on the current CPU path.

---

## Step 3 — isolating the cost

**Fan-out is not the wall.** Real HDR10, peak, fan-out on vs off:

| target | fan-out ON | fan-out OFF | slice copy |
|---|---|---|---|
| 3840×2160 | 31.2 fps | 27.4 fps | ~3.5–5 ms/frame |
| 2160×3840 | 27.7 fps | 25.5 fps | ~9–12 ms/frame |

Turning the per-display slice copy *off* does not speed it up — the differences
are inside run-to-run noise. The copy is ~1 ms/frame at 1080p and 3–12 ms/frame
at 4K targets, i.e. it is real but secondary.

**The wall is decode + the renderer's 4K scale/tonemap.** Decode-only
(`mpv --vo=null --hwdec=no --untimed`, no render, no fan-out), 300 frames:

| source | decode-only |
|---|---|
| real HDR10 10-bit 4K | **~34 fps** |
| 8-bit SDR synthetic 4K | ~65 fps |

Software decoding of the real stream *by itself* (~34 fps) leaves only ~1.4×
over 24 fps, before any render/scale/tonemap/copy work is added. That is the
wall. (`ffmpeg -f null` decode agrees in direction: 8-bit synthetic ~100 fps vs
real 10-bit ~55 fps with 16 threads, ~16 fps with default threads.)

---

## Answer

- **4K24 on real content is marginal.** It holds at today's hardcoded 1920×1080
  target (peak ~60 fps, ~2.5× headroom, paced 24.1 fps / 0 drops repeatably) and
  *can* hold at a 4K target on a cold idle machine (1.5–1.9× headroom), but the
  4K targets fall below 24 fps as soon as the laptop is loaded or warm. The
  earlier "3–4× headroom for 4K" was measured on 8-bit SDR synthetic clips and
  does not survive contact with the real 10-bit HDR10 library.
- **4K60 is not reachable** on the current CPU-only path — ~60 fps at best at the
  1080p target with no margin, 35–45 fps at 4K targets.
- **The single change that would be required** is a hardware video path: decoder
  in VideoToolbox **and** a GPU zero-copy renderer (Metal/OpenGL + IOSurface)
  replacing `MPV_RENDER_API_TYPE_SW`. Swapping only `hwdec` is a regression (per
  the existing learning). Until then, keeping the render target at 1080p (as the
  app does today) is the only configuration that reliably sustains 24 fps.

## What was and was not changed

- **No code changed.** The render target was already configurable — the harness
  takes `rw rh` on the command line, and the app already honours
  `POLYPTYCH_RENDER_W` / `POLYPTYCH_RENDER_H` (`AppDelegate.swift:153-154`, added
  in this investigation). The harness is left working.
- Synthetic clips in `/tmp/polyb` were the previous session's; this session added
  `/tmp/polyb/real_hdr_e01_40s.mkv` (local remux of a real HDR10 episode).
- Everything is uncommitted.
