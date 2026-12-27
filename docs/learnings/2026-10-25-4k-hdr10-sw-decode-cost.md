# 4K HDR10 costs far more to software-decode than 8-bit SDR

**Date:** 2026-10-25 (investigation only)

## Symptom

Benchmarks with **synthetic 8-bit SDR** 4K clips said the SW render path had
"3–4× headroom" at 24 fps and could even do 60 fps. The **real** library
(`/Volumes/media/tvshows/Dynasties`, 4K HEVC) did not behave that way: peak
throughput at the same targets was ~1.4–1.8× lower, and 4K60 was unreachable.

## Cause

The real episodes are **10-bit HDR10**: HEVC **Main 10**, `yuv420p10le`,
`bt2020nc` / `smpte2084` (PQ) / `bt2020`, ~48–52 Mbps. Decoding 10-bit and then
running mpv's HDR→SDR tone-map (`PQ`/`BT.2020` → `BT.709`) plus a 4K software
scale inside the `MPV_RENDER_API_TYPE_SW` renderer is substantially more
expensive than the 8-bit SDR path. Decode-only throughput for a real episode was
~34 fps versus ~65 fps for the 8-bit synthetic clip (same window).

## Fix / takeaway

- **Benchmark against real content.** Synthetic test patterns understate the cost
  of 10-bit HDR10 by ~2×; conclusions drawn from them (headroom, 60 fps
  feasibility) do not transfer.
- For true 4K HDR, the CPU-only SW path is the wall; a hardware path
  (VideoToolbox **plus** a GPU zero-copy IOSurface/Metal renderer) is required.
  Swapping `hwdec` alone is a regression — see
  `2026-06-21-m2-software-decode-faster.md`.
- **Measurement trap:** this Mac is fanless and throttles; load (Spotlight on the
  media, Time Machine) swung 6→45 and throughput drifted ~2.5× within one
  session. Only paired, same-window comparisons are trustworthy.
- The test media live on an **SMB network share**, so anything measured straight
  off the mount is I/O-starved; remux a segment to local disk first.
