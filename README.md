# Folio

Folio is a calm, offline-first EPUB reader for iPhone with synced on-device
audiobook narration. Open an EPUB, read it in a paginated Liquid Glass reader,
or press play and listen while sentences highlight in sync.

## Features

- Pure-Swift ZIP/EPUB parser — no third-party dependencies for reading
- CoreText pagination anchored by chapter and character offset, so your place
  survives font and layout changes
- On-device narration with [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M)
  (voice: `af_heart`) via [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) —
  no server, no API keys, works in airplane mode
- Lookahead audio caching: the current page plus the next three pages are
  pre-rendered in the background, with per-page rendering progress
- Whole-book background pre-rendering with per-chapter progress, pause/resume,
  and a rendered-audio storage manager
- Sentence/word highlighting, tap-a-sentence seeking, 0.75x–2.0x
  pitch-preserved speed control, background audio, Lock Screen controls,
  sleep timer
- Permanent 2-thread CPU cap on synthesis so rendering stays gentle
- Live in-app stats page (CPU, memory, thermal state, synthesis speed)
- Themes: Auto, Paper, Sepia, Midnight; built-in sample book

## Requirements

- iOS 26, Xcode 26
- An iPhone (developed on iPhone 16 Pro Max)

## Setup

The Kokoro model files are **not** in this repository (the FP32 model alone is
~311 MB). Download them once before building:

1. Download `kokoro-multi-lang-v1_0.tar.bz2` from the sherpa-onnx TTS models
   release: <https://github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models>
2. Unpack it and place these items in `Folio/Kokoro/`:

   ```text
   Folio/Kokoro/model.onnx          (Kokoro-82M v1.0 weights, FP32)
   Folio/Kokoro/voices.bin          (contains af_heart at speaker ID 3)
   Folio/Kokoro/tokens.txt
   Folio/Kokoro/lexicon-us-en.txt
   Folio/Kokoro/espeak-ng-data/     (entire directory)
   ```

   Note: use the **v1_0** model, not v1_1 — in v1_1 speaker ID 3 is a
   different voice, not `af_heart`.

3. Open `Folio.xcodeproj` in Xcode. The sherpa-onnx Swift package
   (exact version 1.13.5) resolves automatically via Swift Package Manager.
4. Select your signing team, then Run on your iPhone.

First play takes a few seconds while Kokoro loads and renders page one;
after that, pages are cached on disk and play instantly.

## Deploy to iPhone (no Xcode Run)

Signing only works inside the macOS GUI login session (keychain unlocked
there); over SSH codesign fails with `errSecInternalComponent`. So deploys
run through a LaunchAgent in the GUI session:

1. One-time: install `com.harsha.folio-deploy` LaunchAgent pointing at
   `~/projects/Folio/deploy.sh` (see git history / Scarlett's notes).
2. Deploy: `launchctl kickstart gui/501/com.harsha.folio-deploy`
   (works over SSH), then watch `/tmp/folio-deploy.log`.
3. `deploy.sh` builds for the paired iPhone, installs via
   `devicectl device install app`, and launches `com.harsha.folio`.

Requirements: Mac awake and logged in, iPhone paired/available in
`xcrun devicectl list devices`.
