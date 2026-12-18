# PureMusic iOS («Н.Музыка» / Plastinka)

A personal, no-bullshit, sideloaded iOS music player built from scratch in Swift 6 and C. Designed for local-first ownership, transparent quality-per-byte Opus/CAF storage, real-time custom DSP, and fast offline-first library navigation on ~2,000+ tracks.

> **Sideload-only project.** Built for personal use with a free Personal Team (7-day re-signing via Xcode or [SideStore](docs/guides/2026-12-07-sidestore.md)). Not intended for the App Store.

## Screenshots

| Library («Моё») | Now Playing | Liked Tracks |
| :---: | :---: | :---: |
| <img src="docs/screenshots/01-mine.png" width="240" alt="Library root screen" /> | <img src="docs/screenshots/02-now-playing.png" width="240" alt="Now Playing screen" /> | <img src="docs/screenshots/03-liked.png" width="240" alt="Liked tracks screen" /> |

| Home & Wave | Equalizer (AutoEQ + Taste) | Settings |
| :---: | :---: | :---: |
| <img src="docs/screenshots/05-home.png" width="240" alt="Home screen with My Wave and Daily Playlist" /> | <img src="docs/screenshots/04-equalizer.png" width="240" alt="Equalizer with AutoEQ and taste curve" /> | <img src="docs/screenshots/06-settings.png" width="240" alt="Settings screen" /> |

## Highlights

- **Custom Gapless `AVAudioEngine` + C Real-Time DSP (`Player`, `Equalizer`)**
  - Replaced `AVQueuePlayer` + `AVAudioMix` (which introduced ~400 ms gapless glitches and leaked ~174 KB/track via `scheduleFile`) with a custom C audio render unit (`PLRenderUnit`), 6-buffer PCM pool, and 160 ms Opus seek preroll.
  - 10-band parametric EQ powered by Accelerate SIMD (`vDSP_biquadm`), per-output profiles (headphones / car / speaker), 795 searchable Rtings AutoEQ headphone corrections, true-peak limiter, loudness normalization (`Off` / `-11 LUFS` / `-14 LUFS`), and a 3-band maximizer («Louder»).
  - **Bayesian Ear-Fitting EQ (`Plan 31`):** 5-axis taste calibration (bass, warmth, presence, high, air) via Koyama Sequential Line Search (ARD-SE Gaussian Process + probit likelihood + Laplace approximation), live ±0.3 dB loudness-matched playback, and blind N-of-N validation.
- **Quality-per-Byte Opus/CAF Storage (`Packer`, `Core`)**
  - Encodes and remuxes directly on-device via Apple AudioToolbox `ExtAudioFile` (`VariableConstrained` + `ReserveDuration` + Apple 28-byte Opus cookie) without bundling `libopus`.
  - Never-worse re-encode rule (`0.8×`), EBU R128 / BS.1770-4 loudness metering, square HEIC covers (1200 px + 200 px thumbnails with dominant scene color), and lossless SQLite snapshots (`GRDB`, schema v17).
- **Multi-Source Discovery & On-Device Streaming (`Sourcing`, `Downloader`)**
  - Unified search & streaming across YouTube Music / YouTube, Yandex Music, SoundCloud (HLS), Bandcamp, Internet Archive, and Jamendo, plus shared byte-range streaming cache (`ByteStore`) and background downloads.
- **Smart Library & Fast Fuzzy Search (`Library`, `Presentation`)**
  - Inverted phonetic vocabulary search supporting RU↔EN transliteration and phonetics, Damerau-Levenshtein typo tolerance, QWERTY↔ЙЦУКЕН layout switching, and relevance ranking (~6.9 ms/query on 2,500 tracks in unoptimized Debug builds).
  - Persistent track interaction history (clicked / downloaded / liked) for both online and library search.
  - Beat-matched crossfades & Camelot harmonic ordering (`Analysis`), synced lyrics via LRCLIB, Shazam-protocol recognition + Control Center extension, listening stats, Daily Playlist, podcasts, and JSON library export/import.
- **On-Device Stem Separation & Mashups (`Separation`, `Mashup`)**
  - CoreML HTDemucs stem separation (vocals / accompaniment) and 13 one-tap edit styles (Nightcore, Slowed + Reverb, 8D, Acapella, etc.).

## Architecture

The app is a thin SwiftUI shell (`App/`, `Controls/`) over **16 standalone local Swift packages** under `Packages/`, all testable natively on macOS via `swift test` without booting an iOS Simulator:

| Package | Responsibility |
|---|---|
| `Core` | Shared domain models, `QualityLadder`, `StoragePaths`, `ByteStore`, `DebugLog` |
| `Packer` | WebM/Ogg Opus demuxers, CAF writer, AudioToolbox `OpusEncoder`, BS.1770-4 loudness |
| `Sourcing` | Multi-source search & stream resolvers (YouTube/InnerTube, Yandex, SoundCloud, Bandcamp, IA, Jamendo) |
| `Downloader` | Chunked streaming fetcher, `DownloadQueue`, `SaveRouter`, background handoff |
| `Library` | SQLite (`GRDB`) schema v1–v17, observations, sorting, stats, backup import/export |
| `Recognizer` | Title cleaning, iTunes/MusicBrainz/Deezer metadata lookup, HEIC cover pipeline |
| `Player` | Custom `LocalEngine` (`AVAudioEngine` + C `PLRenderUnit`), queue, crossfades, prefetch |
| `Equalizer` | Real-time C DSP (`vDSP_biquadm`, maximizer, limiter), AutoEQ catalog, Bayesian line search |
| `Analysis` | Beat grid, BPM, key/Camelot detection, loudness/spectral features |
| `Separation` | On-device CoreML HTDemucs stem separation |
| `Mashup` | Multi-track clip editor, style presets, offline renderer |
| `LiveCover` | Audio-reactive cover animations |
| `Shazam` | Acoustic fingerprinting and song recognition |
| `Repacker` | Quality-slider repack planner and runner |
| `Settings` | Typed `UserDefaults` settings store |
| `Presentation` | View models, fuzzy search, search history, sorting, playlists, stats formatting |

Design specifications and HTML mockups live in [`docs/superpowers/specs/`](docs/superpowers/specs/).

## Building & Running

### Requirements
- macOS with Xcode 27 or later (Swift 6.4 compiler)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Free Apple ID (or Apple Developer account) for signing

The recommended compiler patch is Swift 6.4.4, included in Xcode 27.3 and pinned by `.swift-version` for Swiftly. Xcode uses Swift 6 language mode.

### Swift quality checks

Install SwiftLint with `brew install swiftlint` (verified with **0.65.1**).
Run `scripts/check-swift-quality.sh` to lint the entire `App` target. Pass
new or edited Swift files as arguments to also check their formatting with
`swift-format` 6.4.4. Set `SWIFT_FORMAT` if using a standalone toolchain.

Format edited files with `xcrun swift-format format --in-place <files>`.
Keep pure file moves byte-identical. The SwiftLint baseline records existing
violations. Remove resolved entries and move entries for files renamed without
edits. New warnings are reported and new errors fail the check.

### Setup
1. Clone the repository and fetch the CoreML HTDemucs model (~200 MB, hosted in GitHub Releases to keep git clone small):
   ```bash
   git clone https://github.com/illaitar/puremusicios.git
   cd puremusicios
   chmod +x scripts/fetch-htdemucs.sh
   ./scripts/fetch-htdemucs.sh
   ```
2. Configure local signing (gitignored):
   ```bash
   cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
   # Set DEVELOPMENT_TEAM and PLASTINKA_BUNDLE_ID in Config/Signing.local.xcconfig
   ```
3. Generate the Xcode project and open it:
   ```bash
   xcodegen generate
   open Plastinka.xcodeproj
   ```

### Running Unit Tests (macOS, no Simulator required)
Each package can be tested independently:
```bash
swift test --package-path Packages/Core
swift test --package-path Packages/Packer
swift test --package-path Packages/Library
swift test --package-path Packages/Equalizer
swift test --package-path Packages/Presentation
```

## License

Personal project published for educational and reference purposes. Third-party dependencies (GRDB, YouTubeKit) and pre-trained HTDemucs weights remain subject to their respective licenses.
