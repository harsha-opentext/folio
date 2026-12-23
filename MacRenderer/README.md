# Folio Mac Renderer (`folio-renderer`)

A small Mac helper that renders Folio narration pages for the iPhone
over your local network — or a direct peer-to-peer Wi-Fi link
when the devices are nearby with no shared network — so page
rendering runs on the MacBook (6 synthesis threads) instead of the
phone (permanently capped at 2).
The iPhone discovers it via Bonjour; no cloud service and no Muse
in the loop.

Engine: Kokoro-82M **v1.0 FP32**, voice `af_heart` (speaker ID 3),
via [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) 1.13.5 —
the same model and package as the iOS app. **Never** point it at
v1.1 model files: in v1.1, speaker ID 3 is a different (Chinese)
voice, not `af_heart`.

## Run it

From this directory:

```sh
swift run -c release folio-renderer -- --model-dir ../Folio/Kokoro
```

or just:

```sh
./run.sh
```

(`run.sh` passes `--model-dir ../Folio/Kokoro` for you; any extra
arguments you give it are forwarded and win.)

Options:

```text
folio-renderer [--model-dir PATH] [--port N] [--name NAME] [--require-pairing]
```

- `--model-dir` — directory with the Kokoro model files (below).
  Default: `../Folio/Kokoro` relative to the current directory,
  else `./Folio/Kokoro`. So running from `MacRenderer/` or from the
  repo root both work without the flag.
- `--port` — TCP port. Default is an ephemeral port; Bonjour
  advertises the actual port, so you normally don't need this.
  Set it only if you want a fixed port (e.g. for a firewall rule).
- `--name` — Bonjour service name shown on the iPhone.
  Default: your Mac's name (System Settings → General → About → Name).
- `--require-pairing` — demand the 6-digit pairing code (below).
  Off by default: no code entry on the phone, tap Render from Mac
  and it just works.

First build downloads and compiles sherpa-onnx, which takes a few
minutes; after that, startup is just model loading (a few seconds).
Leave it running in a Terminal window while you read; Ctrl-C stops it.

## Model files

The model is not in git (same as the iOS app). `--model-dir` must
contain the `kokoro-multi-lang-v1_0` files:

```text
model.onnx
voices.bin
tokens.txt
lexicon-us-en.txt
espeak-ng-data/     (entire directory)
```

If you already build the iOS app, `../Folio/Kokoro` already has
exactly these — that's the default. Otherwise download
`kokoro-multi-lang-v1_0.tar.bz2` from the sherpa-onnx TTS models
release (<https://github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models>)
and unpack it somewhere, then pass that directory as `--model-dir`.

## Pairing (off by default — LAN trust)

By default there is **no pairing code**: start the helper, tap
**Render from Mac** in Folio, and rendering starts. Anyone on the
same local network who can reach the Mac could likewise request
renders — that is the trade-off, acceptable on a trusted home
Wi-Fi, and why you should not run the helper on networks you don't
trust (cafés, hotels) or port-forward it.

To demand a code instead, start with `--require-pairing`
(`./run.sh --require-pairing`). The helper then prints a 6-digit
code; enter it once in Folio (the code field appears only if the
Mac rejects the codeless hello). The code is persisted at
`~/.folio-renderer/pairing-code` (mode `0600`), so it stays the same
across restarts. To force re-pairing, stop the helper, delete that
file, and start it again with `--require-pairing`.

## Firewall / local-network notes

- The helper listens on TCP and advertises Bonjour service type
  `_folio-render._tcp` with peer-to-peer enabled. Both devices on
  the same Wi-Fi is the normal path; with no shared network, a
  nearby iPhone can still discover and connect over a direct
  peer-to-peer (AWDL) link. It does not work over the internet,
  and guest-network / client-isolation Wi-Fi will block the
  infrastructure path (peer-to-peer may still get through).
- macOS may ask **"Do you want the application 'folio-renderer' to
  accept incoming network connections?"** the first time — click
  **Allow**. If you clicked Deny, fix it in System Settings →
  Network → Firewall → Options…, find `folio-renderer`, and set it
  to "Allow incoming connections". (With `swift run`, the binary
  lives under `MacRenderer/.build/…`; rebuilding can occasionally
  make macOS ask again.)
- On the iPhone, Folio needs the **Local Network** permission
  (Settings → Privacy & Security → Local Network → Folio) for
  Bonjour discovery to see the Mac.
- If the Mac sleeps, rendering stops; the phone falls back to
  on-device rendering. Keep the Mac awake (plugged in, lid open or
  clamshell with external display) for long listening sessions.

## Security limits (v1)

- **LAN/nearby only, LAN trust by default.** Anyone who can reach
  the Mac on the local network — or, with peer-to-peer enabled,
  a nearby device over AWDL — can connect and request renders;
  there is
  no authentication unless you start with `--require-pairing`.
  Don't port-forward this, don't expose it through a tunnel, and
  don't run it on networks you don't trust (cafés, hotels).
- **The pairing code (opt-in) is a shared secret, not strong
  auth.** Six digits, checked once per connection, no rate
  limiting or lockout. It stops casual/accidental connections; it
  would not stop a determined attacker already on that network.
- **No TLS in v1.** Book text (sentence by sentence) and rendered
  audio cross the LAN in cleartext, as does the pairing code when
  used. On a home network this is the usual trade-off for a
  personal helper.
- Logs go to stdout and include at most the first ~40 characters of
  a page's first sentence plus the book title — enough to see what
  job is running, not a copy of your book.

## Protocol (for the iOS side)

Frame, both directions: `UInt32 BE headerLength`, header JSON
(UTF-8), `UInt32 BE payloadLength`, payload bytes.

Requests (iPhone → Mac), empty payload:

```json
{"type":"hello","clientName":"iPhone"}   (pairingCode only with --require-pairing)
{"type":"renderPage","requestID":"<uuid>","bookTitle":"…",
 "sentences":[{"id":0,"text":"…","endsParagraph":false}]}
```

Responses (Mac → iPhone):

```json
{"type":"helloOK","name":"<mac name>","engine":"kokoro-v1.0-fp32-af_heart","version":1}
{"type":"sentence","requestID":"…","index":0,"sentenceID":0,"sampleRate":24000}
{"type":"progress","requestID":"…","done":1,"total":5}
{"type":"pageDone","requestID":"…"}
{"type":"error","requestID":"…","message":"…"}
```

- `sentence` payload = Int16 little-endian mono PCM at `sampleRate`.
  It is followed by a `progress` frame counting delivered sentences.
- Pages render one at a time, in arrival order (queued, not
  rejected). Disconnecting cancels the in-flight/queued job between
  sentences; synthesis of a single sentence is not interruptible.
- `error` may omit `requestID` for `hello`/framing failures, after
  which the connection is closed.
- Header limit 1 MiB, request payload limit 16 MiB.

## Layout

```text
Package.swift
Sources/folio-renderer/
  main.swift          CLI, model-dir resolution, startup/shutdown
  Server.swift        NWListener + Bonjour, sessions, render queue
  Protocol.swift      frame codec, request/response headers, PCM
  RenderEngine.swift  RenderEngine protocol + KokoroEngine
  Support.swift       logging, pairing-code persistence
run.sh                convenience launcher
```

A future engine (Chatterbox, F5-TTS, …) slots in as another
`RenderEngine` conformer selected in `main.swift`; see the comment
on the protocol in `RenderEngine.swift`.
