# KokoroReader

A lightweight, native macOS menu-bar global text-to-speech reader powered by a local [Kokoro-FastAPI](https://github.com/remsky/Kokoro-FastAPI) server.

Unlike clipboard-only TTS wrappers, KokoroReader integrates directly with macOS Accessibility (`AXTextMarkerRange` / `AXBoundsForTextMarkerRange`) to support **full-sentence snapping**, **paragraph-by-paragraph auto-continuation**, **code-block stopping**, and **real-time word-level in-place highlighting** across Safari, Chromium browsers, and Electron/VS Code webviews—with an automatic **macOS 26 Liquid Glass** karaoke subtitle bar fallback everywhere else.

## Features
- **Global Hotkey (`⌥Esc`)**: Select any text (even just a few words mid-sentence) and press `Option+Esc` to start reading; press `Option+Esc` again to pause/resume (or jump directly to a newly selected passage).
- **Live Speed Shortcuts (`⌥-`, `⌥=`, `⌥0`)**: While a reading session is active or paused, press `Option+-` (`⌥-`) to slow down by `0.10x`, `Option+=` (`⌥=`) to speed up by `0.10x` (range `0.75x–2.25x`), and `Option+0` (`⌥0`) to reset to `1.00x` with real-time pitch-preserving adjustment and a compact floating speed pill when the Subtitle HUD is hidden. Inactive when idle so normal Option-key typing in other apps stays untouched.
- **Smart Sentence Snapping & Streaming Pipeline**:
  - Automatically snaps partial selections outward to full sentence boundaries.
  - Client-side English sentence segmentation (`NLTokenizer` + technical/academic abbreviation protection, PDF de-hyphenation, glued-sentence recovery).
  - Producer-consumer prefetch pipeline (`Lookahead = 2`) calling `/dev/captioned_speech` for 24 kHz raw PCM + word-level timestamps, played seamlessly through `AVAudioEngine`.
- **Auto-Continue with Code-Block Stop**:
  - Continues reading across paragraphs automatically in Safari, Chrome/Arc, and VS Code AI chat panels (Antigravity, Claude Code, etc.).
  - Skips interleaved UI buttons, icons, navigation bars, and embedded article callouts; stops cleanly right before code blocks.
- **Dual-Track Synchronized Highlighting**:
  - **Track A (In-Place Screen Overlay)**: Multi-monitor and Retina aware click-through overlay drawing per-line sentence boxes and a real-time word highlight synced via a monotonic fuzzy word aligner (handles normalized tokens like `$100` → `one hundred dollars`), with scroll and app-switch drift guards.
  - **Track B (Liquid Glass Subtitle HUD)**: Native macOS 26 `NSGlassEffectView` (masked `NSVisualEffectView` on macOS 14–25) non-activating floating karaoke bar with Play/Pause, Previous/Next sentence, speed toggle, and Stop controls whenever screen geometry is unavailable or scrolled out of view.

## Prerequisites
- macOS 14.0+ (macOS 26.0+ for native Liquid Glass HUD)
- Xcode Command Line Tools (`swiftc` / `swift`) — full Xcode is **not** required
- A running local `Kokoro-FastAPI` server at `http://127.0.0.1:8880` (supporting `/dev/captioned_speech` and `/v1/audio/voices`)

## Quick Start
```bash
git clone https://github.com/Harrinive/KokoroReader.git
cd KokoroReader

# Run self-tests (zero Xcode dependency)
swift run KokoroReaderSelfTest

# Optional (recommended): create a local self-signed code-signing cert so
# macOS Accessibility permissions persist across rebuilds
./scripts/setup_signing_cert.sh

# Build and launch KokoroReader.app
./scripts/build_app.sh
open build/KokoroReader.app
```

On first launch, grant Accessibility permission to **KokoroReader** in:
**System Settings → Privacy & Security → Accessibility**

## Architecture & Extensibility
`KokoroReaderCore` is cleanly decoupled from `KokoroReaderApp` so extending support to new apps, filters, TTS providers, or UI surfaces requires minimal code:

- **New App Adapters**: Conform to `DocumentAdapter` (`DocumentSession` + `TextAnchor`) in `Sources/KokoroReaderCore/Capture/` and register with `CaptureManager.register(_:)` at higher priority (e.g., Zotero PDF, Obsidian, or a browser companion).
- **Content Filtering Rules**: Implement `ContentFilterRule` in `Sources/KokoroReaderCore/Capture/ContentFilter.swift` to customize skip/stop behavior per app or DOM structure.
- **TTS Backends**: Implement `TTSProvider` in `Sources/KokoroReaderCore/TTS/`.
- **UI & Highlighters**: Subscribe to `ReadingEngine.addObserver(_:)` for live `PlaybackSnapshot` updates.

## License
MIT
