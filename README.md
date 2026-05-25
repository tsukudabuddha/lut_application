# lutbake

Fast batch 3D LUT applier for macOS, built on AVFoundation + Core Image. Bakes
`.cube` LUTs into a folder of video files using the GPU via VideoToolbox decode
→ CIColorCube grading → VideoToolbox HEVC encode — frames stay on GPU between
decode and encode (IOSurface-backed pixel buffers, no CPU readback).

## Why

`ffmpeg -vf lut3d=` is great but applies the LUT on CPU after a software
YUV→RGB conversion. On Apple Silicon, the GPU path is a much better fit:
roughly **~3× realtime per clip** (e.g. ~3.5s wall time for a 10s 4K HEVC
clip on an M1 Max), and the metadata pipeline preserves the source file's
capture date across every surface — `mvhd`, `tkhd`, `mdhd`, container metadata
atoms, and filesystem birthtime/mtime — so Finder, Photos, QuickTime, and
ffprobe all see the original timestamp on the baked file.

## Build

Requires macOS 13+ and a recent Swift toolchain (tested on Swift 6.3).

```bash
swift build -c release
.build/release/lutbake --help
```

## Usage

Process all videos in one folder, writing graded HEVC `.mp4`s to another:

```bash
.build/release/lutbake \
  --input /Volumes/SD/DCIM \
  --output ~/Movies/Graded \
  --lut ~/LUTs/DJI_DLogM_to_Rec709.cube
```

### Flags

| Flag | Description |
|------|-------------|
| `--input`, `-i` | Source directory of video files. |
| `--output`, `-o` | Destination directory. Created if missing. |
| `--lut`, `-l` | Path to a 3D `.cube` LUT. |
| `--jobs`, `-j` | Parallel clips (default: `cores/2`, capped at 4). |
| `--force`, `-f` | Overwrite existing output files (default: skip). |
| `--small-first` | Order by file size ascending instead of creation date. |
| `--dry-run` | Print the resolved file list without baking. |

Recognized source extensions: `mp4`, `mov`, `m4v` (case-insensitive).

### Example output

```
Parsing LUT: DJI_DLogM_to_Rec709.cube
  → 33³ cube
Found 443 source video(s) in /Volumes/SD/DCIM
Ordering by creation date (oldest first)
→ DJI_20260504194610_0007_D.MP4 (32.1s clip)
[1/443] ✓ DJI_20260504194610_0007_D.MP4 (32.1s clip → 11.4s, 2.8× per-job)  [aggregate: 32.1s at 2.8× realtime]
...
Done in 1h 47m — 443 baked, 0 skipped, 0 failed — baked 3h 12m of source at 1.8× realtime
```

Each completed line shows the source clip duration, the wall-clock time that
clip spent in flight, its per-job realtime ratio, and the running aggregate
throughput across the whole batch. Under concurrency the per-job ratio looks
"slow" (workers share the GPU) — the aggregate is the honest number.

## What gets preserved

| Field | Source | Output |
|-------|--------|--------|
| Filesystem `Date Created` (birthtime) | from source | ✅ |
| Filesystem `Date Modified` | from source | ✅ |
| `mvhd.creation_time` / `modification_time` | from source | ✅ patched post-write |
| Per-track `tkhd.creation_time` / `mdhd.creation_time` | from source | ✅ patched post-write |
| `AVAsset.creationDate` (what Photos sees) | from source | ✅ explicit metadata item |
| Camera-vendor metadata (DJI atoms, etc.) | passed through | ✅ where AVAssetWriter accepts |
| Color tags | whatever the source said | always Rec.709 (output of the LUT) |

## Resume and cancel

- **Resume**: skip-if-exists is the default. Re-run after any interrupt to
  pick up where you left off. Add `--force` to re-bake from scratch.
- **Cancel**: Ctrl-C (or `kill -TERM`) deletes any partial output files
  currently being written, then exits with the conventional signal exit
  code (130 for SIGINT, 143 for SIGTERM). Successfully-baked files stay.
- **Failed clips**: their partial output is removed automatically so a
  later re-run will retry them.

## Performance notes

Single-clip throughput on an M1 Max for 4K HEVC source, 33³ LUT: ~2.8×
realtime. With `--jobs 4`, aggregate batch throughput is ~3× realtime —
sub-linear because one job already saturates a meaningful chunk of the
GPU under unified memory; more parallelism trades wall time for per-clip
slowdown.

For a real-world reference: a 443-clip / 718 GB folder of D-Log M footage
takes ~2-3 hours wall time end-to-end vs. ~12+ hours via `ffmpeg lut3d` on
the same machine.

## How it works

```
AVAssetReader (VideoToolbox decode)
    ↓  CVPixelBuffer, BGRA, IOSurface-backed (stays on GPU)
CIImage with color management disabled
    ↓  LUT operates on raw source code values (matches ffmpeg lut3d)
CIColorCube filter (Metal-backed inside Core Image)
    ↓
CIContext.render(_:to:bounds:colorSpace: nil)
    ↓  CVPixelBuffer drawn from AVAssetWriterInputPixelBufferAdaptor pool
AVAssetWriter (VideoToolbox HEVC encode, Rec.709 color tags)
    ↓
post-write: walk moov box tree and patch every mvhd/tkhd/mdhd timestamp
            to match the source's capture date
```

Audio is decoded to PCM by AVAssetReader, then re-encoded to 192 kbps AAC by
AVAssetWriter (matching the source's channel count + sample rate). MP4
passthrough of arbitrary audio codecs is fragile across container types, so
we re-encode for reliability — at ~192 kbps the cost is negligible.

## Project layout

```
Sources/
  LUTEngine/                    # Reusable library, no CLI deps
    CubeLUTParser.swift         # .cube text → Float32 RGBA blob for CIColorCube
    EncoderSettings.swift       # Codec / container / bitrate config struct
    LUTBaker.swift              # Per-video processor (the hot path)
    BatchProcessor.swift        # Directory orchestration + bounded concurrency
    MP4TimestampPatcher.swift   # Post-write atom-level mvhd/tkhd/mdhd patcher
    Errors.swift
  lutbake/
    main.swift                  # ArgumentParser-based CLI
Tests/
  LUTEngineTests/
    CubeLUTParserTests.swift
```

The engine library has no CLI dependency, so a future SwiftUI GUI can wrap
`LUTBaker` / `BatchProcessor` directly and surface the same `EncoderSettings`
struct as form controls.

## Roadmap

- SwiftUI macOS app wrapping `LUTEngine` — folder pickers, LUT picker, live
  per-clip progress, encoder controls.
- Configurable output codec (ProRes intermediates, H.264 fallback) — already
  modeled in `EncoderSettings`, just not exposed on the CLI yet.
- Color-accuracy verification against `ffmpeg -vf lut3d=` (SSIM/PSNR sweep
  across a representative frame set).
