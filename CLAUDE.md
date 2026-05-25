# CLAUDE.md

Context for working on this codebase. The user-facing intro is in [README.md](README.md) — this file is for the parts that aren't obvious from reading the code.

## Build & verify

```bash
swift build -c release          # release binary at .build/release/lutbake
swift test                      # CubeLUTParser unit tests
.build/release/lutbake --help   # smoke check the CLI surface
```

`swift build` produces a small Sendable warning on `AVAssetWriterInput` / `AVAssetReaderTrackOutput` captures inside the `@Sendable` `requestMediaDataWhenReady` closure. **These are expected and non-fatal** — the captured objects are accessed only on the dedicated `lut.video` / `lut.audio` dispatch queue we pass in, so the threading model is sound. Apple's headers annotate these classes `NS_SWIFT_NONSENDABLE` conservatively. Don't try to "fix" by wrapping or copying.

## Architecture

Two SwiftPM targets:

- **`LUTEngine`** (library) — no CLI dependency, designed so a future SwiftUI GUI can wrap it directly. All public types are `Sendable`.
- **`lutbake`** (executable) — ArgumentParser-based CLI, thin layer over the engine.

When adding GUI-ready settings, extend `EncoderSettings` rather than threading parameters through `LUTBaker.init` — the struct exists specifically so a GUI form can drive it.

## Non-obvious design decisions

### Color management is intentionally disabled

`LUTBaker` builds its `CIContext` with `.workingColorSpace: NSNull(), .outputColorSpace: NSNull()`, and each `CIImage` is constructed with `[.colorSpace: NSNull()]`. The `CIContext.render` call passes `colorSpace: nil`.

This makes the LUT operate on the source's raw pixel code values, matching `ffmpeg -vf lut3d=`. For log-encoded footage (D-Log, S-Log, V-Log, F-Log) this is what you want — the LUT *is* the color transform.

**Don't add a working color space** unless you've thought hard about it. Letting CI auto-convert Rec.709 → linear before the LUT will silently double-correct log footage.

The output is then explicitly tagged Rec.709 via `AVVideoColorPropertiesKey` because that's what the LUTs in this domain produce.

### Audio is decoded → AAC, not passthrough

We tried `outputSettings: nil` (passthrough) first. It silently dropped audio when the source codec didn't cleanly fit the target container. Decoding to PCM and re-encoding to AAC at 192 kbps is robust and the cost is negligible.

If reintroducing passthrough as an option, surface failures loudly — `canAdd(...)` returning false should throw, not silently skip.

### `mvhd.creation_time` has no public AVAssetWriter API

AVAssetWriter stamps movie/track headers with "now". To get the source's capture date into `mvhd`, `tkhd`, and `mdhd`, we walk the MP4 box tree post-write and overwrite the timestamps in place. See `MP4TimestampPatcher.swift`.

Box format notes (for when this needs touching):
- Boxes: 4-byte size + 4-byte type. Size=1 means an 8-byte large-size follows. Size=0 means "to end of file".
- mvhd/tkhd/mdhd payload starts with 1 byte version + 3 bytes flags, then either two 4-byte or two 8-byte timestamps depending on version.
- Timestamps are seconds since **1904-01-01 UTC** (the QuickTime epoch — offset `2_082_844_800` from Unix epoch).
- Container boxes we recurse into: `moov`, `trak`, `mdia`, `edts`, `minf`, `dinf`, `stbl`. Anything else is treated as a leaf.

### Order: patch atoms, *then* copy filesystem timestamps

`MP4TimestampPatcher.patch` opens the file for writing, which causes the kernel to bump the modification time. So `copyFilesystemTimestamps` must run **after** the patcher. The order in `LUTBaker.process` reflects this and should stay that way.

### Symlinks and filesystem attributes

`FileManager.attributesOfItem(atPath:)` does **not** follow symlinks — it returns the link's own attributes. Always call `url.resolvingSymlinksInPath()` first when copying source FS metadata. The `/tmp/lut_test_in/source.MP4 → /Volumes/Extreme Pro/...` test setup specifically tickled this.

### Cancellation cleanup

`lutbake/main.swift` installs `SIGINT`/`SIGTERM` handlers via `DispatchSource.makeSignalSource`. The sources must be retained for the process lifetime — they live in the `installedSignalSources` global. Don't make this a local — it'll be deallocated and the handler will silently stop firing.

`ActiveOutputs` tracks in-flight output URLs (added on `itemStarted`, removed on `itemFinished`). Signal handler drains the set and deletes the files. There's a small race window between `writer.finishWriting` returning and `itemFinished` firing where a successful file could be deleted on signal — accepted as low-probability and not worth additional plumbing.

### Concurrency model

`BatchProcessor.run` uses a manual `TaskGroup` that keeps at most `jobs` tasks in flight, pulling from `items.makeIterator()` as workers free up. The default is `cores/2` capped at 4 — going higher contends on the GPU on unified-memory Macs and *reduces* aggregate throughput.

Skip-if-exists is checked inside each per-clip task (not at discovery), so a re-run after partial completion is naturally idempotent.

## CIColorCube data layout

`CubeLUTParser` outputs the Float32 buffer in the order CIColorCube expects:

- `dimension³ * 4` floats
- Layout: R varies fastest, then G, then B
- Each entry is RGBA; alpha is always 1.0
- Values are normalized to [0, 1] after `DOMAIN_MIN`/`DOMAIN_MAX` remap

This matches the row order .cube files use by spec, so the parser writes entries in file order without re-indexing. If you ever generate LUTs from code, mirror this layout.

## Verification workflow

When changing the hot path (LUTBaker, MP4TimestampPatcher, EncoderSettings):

1. `swift test` — fast sanity check on parsing.
2. Run the CLI against a real clip and confirm:
   - **Streams**: `ffprobe -v error -show_streams <out>` shows HEVC + AAC, correct duration, color_space/transfer/primaries = bt709.
   - **Timestamps**: `stat -f '%SB %Sm' <out>` matches source; `ffprobe -show_entries format_tags=creation_time` shows source's capture date.
   - **Aggregate**: CLI's final summary line shows ≥ 2× realtime on a single 4K HEVC clip (M1 Max baseline).
3. For color-correctness changes, eyeball the output in QuickTime against a known-good ffmpeg `lut3d` bake.

There's a `/tmp/probe_meta.swift` ad-hoc script that dumps all asset metadata formats — useful when debugging what AVAssetWriter preserved/dropped. Not committed; recreate as needed.

## Known gaps

- No end-to-end engine tests (would need committed sample fixtures or a small synthetic generator). Only the parser is unit-tested.
- No CI configured.
- Color accuracy hasn't been formally compared to ffmpeg via SSIM/PSNR sweep.
- The `EncoderSettings` ProRes branches are wired but not exercised — the CLI only exposes HEVC.

## Git conventions

- Commit subject is imperative, ≤ ~70 chars, no trailing period.
- Body explains the *why*, not the *what* the diff already shows.
- Two-author trailer (`Co-Authored-By:`) only when actually co-authored.
- `.claude/settings.local.json` is gitignored (it churned noisily with allowlist updates).
