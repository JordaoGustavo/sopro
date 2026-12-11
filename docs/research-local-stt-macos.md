# Local speech-to-text on macOS: what Perssua did, what the “side processor” is, and how to build a native Wispr Flow–style app

**Date:** 2026-08-28  
**Question:** How did local, fast speech-to-text on macOS get solved (Neural Engine / sidecar process), what did Lucas Montano ship in Perssua, and how should a native macOS dictation app implement the same thing with no cloud cost?

---

## Short answer

Two different ideas got mixed together, and both are real:

1. **Side processor = Apple Neural Engine (ANE).** A dedicated neural coprocessor on Apple Silicon, separate from CPU and GPU. Core ML can send Whisper / Parakeet layers there. This is the “run a local model on a side chip, very fast, low power” trick that showed up publicly around 2023–2024.
2. **Side process = a native worker binary.** Keep the speech model loaded in a long-lived process (`whisper-cli`, `whisper-server`, `llama-server`) so the UI process never loads the model and never fights Chromium/Electron for GPU memory.

Lucas Montano’s **Perssua** (not “Pursua”) uses (2), not (1). In the write-up he published, transcription is `whisper.cpp` via spawned `whisper-cli` on Metal/CPU, and the LLM is a persistent `llama-server`. He did **not** publish an ANE/WhisperKit implementation.

For a **native** Wispr Flow clone on a Mac, do **not** copy Perssua’s Electron + spawn-per-chunk design. Load a Core ML speech model in-process (or in an XPC worker) and pin it to **CPU + Neural Engine**. That is the current local-fast path.

Wispr Flow itself is cloud-only. Its own docs say transcription happens in the cloud and there is no offline mode.

---

## 1. What you remembered: the Apple Neural Engine

Apple Silicon Macs have three compute units Core ML can use: CPU, GPU, and **Neural Engine**. You do not call the Neural Engine with a public low-level API. You compile a model to Core ML and tell Core ML which units it may use.

Official control surface ([`MLComputeUnits`](https://developer.apple.com/documentation/coreml/mlcomputeunits)):

| Case | Meaning |
| --- | --- |
| `all` | OS may use CPU, GPU, **and Neural Engine** |
| `cpuAndNeuralEngine` | CPU + Neural Engine, **not GPU** |
| `cpuAndGPU` | CPU + GPU, not Neural Engine |
| `cpuOnly` | CPU only (background-safe / GPU busy) |

`cpuAndNeuralEngine` is the important one for a dictation app: speech inference stays off the GPU so the UI, games, and video calls keep Metal. FluidAudio’s production default is exactly this.

whisper.cpp documents the same coprocessor path for its encoder: on Apple Silicon, encoder inference can run on the ANE via Core ML, “more than x3 faster compared with CPU-only execution.” First run is slow because “the ANE service compiles the Core ML model to some device-specific format.”

That is the article-shaped fact from a few years ago: **Whisper encoder on the Neural Engine via Core ML**.

A later research path (2026) is **ANEForge**: a direct ANE encoder backend for whisper.cpp, claimed ~2× faster than the Core ML encoder and ~5× lower energy, but it reaches the ANE through private Espresso/`e5rt` symbols. That is not App Store-safe. Treat it as research, not as a shipping strategy.

---

## 2. What Lucas Montano actually shipped in Perssua

Primary source: [rodando IA local no Perssua: um deep dive técnico](https://www.tabnews.com.br/lucasmontano/rodando-ia-local-no-perssua-um-deep-dive-tecnico) (TabNews, ~8 months before this note). Product site: [perssua.com](https://perssua.com/en). Internal config dir in the post: `~/.strawberry/`.

Perssua is an **Electron meeting copilot** (live suggestions during a call), not a Wispr Flow–style system-wide dictation overlay. Local mode is a sidecar-binaries architecture:

```
renderer (Chromium / React)
  LocalWhisperRealtime.js  ──IPC──►  main (Node)
  LocalProvider.js                     LocalWhisperService  ──spawn──►  whisper-cli
                                       LocalLLMService      ──HTTP──►  llama-server :52845–52855
```

Quoted from the post: “dois processos nativos rodando em background. llama-server escuta numa porta alta. whisper-cli é invocado por spawn a cada chunk. tudo isolado do chromium sandbox.”

### Speech path (as published)

- Capture: `AudioContext` at **16 kHz** (what whisper.cpp expects).
- Float32 → PCM16 Int16, base64, IPC to main.
- Sliding window: 3 s windows, 0.5 s overlap.
- VAD: RMS threshold 500. Silence > 500 ms after speech → flush.
- Buffer cap: 20 s.
- Timeout: `15s + (10s × seconds of audio)`, then `kill -9`.
- Overlap dedupe by suffix/prefix match.
- Binary: `electron/native/whisper/bin/darwin-arm64/whisper-cli` compiled **with Metal**. Intel build has Metal off.
- Models: ggml Whisper `tiny` / `base` / `small` / `medium`, Q4_K_M, from Hugging Face.
- GPU crash recovery: marker file `~/.strawberry/.whisper_gpu_unsafe` (or `app.getPath('userData')/.whisper_gpu_unsafe` in the snippet). If the process dies dirty, next run is CPU-only.

### LLM path (as published)

- Persistent `llama-server` on `127.0.0.1`, ports 52845–52855.
- OpenAI-compatible JSON so the UI does not know if the backend is GPT or local Gemma.
- Default on macOS: **`-ngl 0`** (no Metal offload). Reason given: Metal + Electron/Chromium fight for GPU and the UI freezes.
- Auto-tune on OOM: drop GPU layers → shrink context → shrink batch. Save the working config.
- Idle shutdown after 10 minutes.
- Later (v0.20.0): on-demand CUDA bundle for Windows NVIDIA, documented in [Um Build CUDA para o Nosso App](https://www.tabnews.com.br/lucasmontano/um-build-cuda-para-o-nosso-app). That post is about the **LLM** sidecar, not STT.

### What he did **not** publish

- No WhisperKit / Core ML / ANE speech path.
- No public source for Perssua (GitHub `lucasmontano` has no Perssua repo).
- No second TabNews post that describes a new persistent Whisper worker. The “worker” you heard him talking about is either (a) the existing `llama-server` + `whisper-cli` pair, or (b) the obvious next step that the spawn-per-chunk design forces: **keep Whisper loaded**.

### The worker gap in his own design

Spawning `whisper-cli` per 3-second chunk reloads (or at least re-inits) the model over and over. That is the classic latency tax. The fix, used everywhere else in this stack, is a **long-lived worker that loads the ggml/Core ML model once**:

| Worker | What it keeps resident | Interface |
| --- | --- | --- |
| `llama-server` (what Perssua already does for LLM) | GGUF weights | HTTP OpenAI-compatible |
| `whisper-server` ([whisper.cpp `examples/server`](https://github.com/ggml-org/whisper.cpp/tree/master/examples/server)) | ggml Whisper | HTTP `POST /inference` |
| `argmax-cli serve` ([WhisperKit local server](https://github.com/argmaxinc/argmax-oss-swift)) | Core ML Whisper on ANE | OpenAI `POST /v1/audio/transcriptions` and `/translations` |
| Native XPC service (macOS way) | Same models, in-process to the helper | XPC, not HTTP |

whisper.cpp also ships `whisper-stream` (SDL2 mic, step 500 ms / length 5000 ms) as the naive realtime example. That is a persistent process, not spawn-per-chunk.

If Lucas is “working on a worker to improve local translation / STT,” the engineering move that matches his published architecture is: **stop spawning `whisper-cli`; run `whisper-server` (or an in-process/XPC Whisper) the same way he already runs `llama-server`.** I could not find a later public spec of that worker beyond the TabNews deep dive.

---

## 3. Wispr Flow vs what we want

Wispr Flow’s own help center:

- Hold hotkey → record → release → paste into the focused app.
- “Flow transcribes in the cloud, so there is no offline transcription on any platform.”
- Desktop paste is clipboard + restore; some apps need a fallback.

So Flow is the **UX** to copy (global hotkey, dictation, paste anywhere). It is not the **runtime** to copy. Local clones that already ship this UX on Apple Silicon typically use WhisperKit or FluidAudio on the Neural Engine (Susurr, MetaWhisp, VoxPrompt, Yappy, Superwhisper, Fisper, etc.).

Perssua is a different product: always-on meeting transcription + LLM suggestions, Electron, local optional.

---

## 4. The 2026 local STT menu (primary sources)

### A. FluidAudio + NVIDIA Parakeet on ANE — fastest native dictation

- Repo: [FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio)
- Docs: [docs.fluidinference.com](https://docs.fluidinference.com/introduction)
- Claim in README: inference offloaded to ANE, “minimizing CPU usage and avoiding GPU/MPS entirely.”
- Batch: Parakeet TDT 0.6B v3 (25 European languages) or v2 (English-only, better recall). Official getting-started: ~120× real-time on M4 Pro for batch.
- Streaming: Parakeet EOU 120M, chunks 160 / 320 / 1600 ms, built-in end-of-utterance.
- Audio contract: **16 kHz mono Float32**, via their `AudioConverter`.
- Default compute units in their API docs: `.cpuAndNeuralEngine`.

Best default if the app is English (or the 25 European languages) and you want Wispr-like snappiness.

### B. WhisperKit (Argmax) — Whisper on Core ML / ANE, 99 languages

- Package: [argmaxinc/argmax-oss-swift](https://github.com/argmaxinc/argmax-oss-swift) (formerly `argmaxinc/WhisperKit`)
- Requirement: macOS 14+, Xcode 16+.
- Models: pre-converted Core ML on Hugging Face [`argmaxinc/whisperkit-coreml`](https://huggingface.co/argmaxinc/whisperkit-coreml). Recommended: `large-v3-v20240930_626MB` (accuracy) or turbo variant (speed on Mac).
- Streaming: `AudioStreamTranscriber` (mic → VAD → live transcript). CLI: `argmax-cli transcribe --stream`.
- Translation: Whisper’s built-in **translate-to-English**, plus local server `POST /v1/audio/translations`.
- Local server: OpenAI Audio API on localhost (`argmax-cli serve`). This is the worker pattern for non-native apps.

Use this if you need Portuguese, Japanese, etc. beyond Parakeet’s 25 European languages, or if you want Whisper-compatible prompts / translate-to-English.

### C. Apple SpeechAnalyzer / SpeechTranscriber — OS model, macOS 26+

- [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer) — iOS 26 / macOS 26.
- WWDC25 session 277: new on-device STT model, long-form and distant audio, used by Notes. Assets via `AssetInventory`. Results as `AsyncSequence`. `prepareToAnalyze` to preheat. `SpeechDetector` for VAD. Fallback: `DictationTranscriber`.
- Fully on-device. Locale coverage is Apple’s list, not Whisper’s 99 languages.

Use as a **zero-download** backend on macOS 26+, with WhisperKit/FluidAudio as fallback for unsupported locales.

### D. whisper.cpp — what Perssua uses; ANE only if you add Core ML

- [ggml-org/whisper.cpp](https://github.com/ggml-org/whisper.cpp)
- Default Mac path: Metal GPU + CPU. **ANE only if built with `-DWHISPER_COREML=1`** and a generated `*-encoder.mlmodelc`.
- Realtime: `whisper-stream`. Worker: `examples/server` (`POST /inference`, `POST /load` to switch models without restart).
- Good as an Electron/CLI sidecar. Worse as the core of a native Swift app than A or B.

### E. mlx-whisper — Apple MLX, GPU unified memory, Python

- [ml-explore/mlx-examples/whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper)
- `pip install mlx-whisper`. Runs on the GPU via MLX, not the Neural Engine.
- Fine for a Python prototype. Wrong runtime to embed in a native Swift app (Python + ffmpeg + GPU contention).

### F. On-device translation (text), separate from STT

Whisper “translation” means **speech → English text**. Arbitrary language-to-language is a second model.

Apple [Translation](https://developer.apple.com/documentation/translation) / [`TranslationSession`](https://developer.apple.com/documentation/translation/translationsession):

- “All translations using the `TranslationSession` class are processed on the user’s device.”
- Models are shared with the system Translate app; user may need to download a language pair.
- macOS 15+ (WWDC24). For no-UI contexts: `init(installedSource:target:)` if languages are already installed.

Pipeline for “local STT + local translation”:

```
mic → ASR (Parakeet / Whisper / SpeechTranscriber)
    → TranslationSession (or Whisper translate-to-English)
    → optional local LLM cleanup
    → paste
```

---

## 5. Recommended architecture for *this* app (native, Wispr-like, $0 inference)

Target: Apple Silicon, macOS 14+, menu-bar SwiftUI app. No Electron.

```
┌─────────────────────────────────────────────────────────────┐
│  App (SwiftUI menu bar)                                     │
│    Hotkey (KeyboardShortcuts / CGEvent tap)                 │
│    HUD waveform                                             │
│    Text insertion (AX + clipboard restore)                  │
└───────────────┬───────────────────────────┬─────────────────┘
                │ in-process or XPC         │ optional XPC
                ▼                           ▼
        ┌───────────────┐           ┌──────────────┐
        │  ASR engine   │           │  LLM cleanup │
        │  FluidAudio   │           │  llama.cpp   │
        │  or WhisperKit│           │  or MLX Swift│
        │  computeUnits │           │  -ngl modest │
        │  = cpu+ANE    │           └──────────────┘
        └───────┬───────┘
                ▼
        Apple TranslationSession (if target ≠ source)
```

### Why not copy Perssua 1:1

| Perssua choice | Why it exists | Native dictation instead |
| --- | --- | --- |
| Electron | UI speed for a web person | SwiftUI menu bar |
| Spawn `whisper-cli` per chunk | Isolate crashy Metal from Chromium | Keep model loaded; ANE does not crash the GPU the same way |
| Metal Whisper | ggml default on Mac | Core ML `cpuAndNeuralEngine` so GPU stays free |
| `-ngl 0` on llama | Chromium + Metal OOM | No Chromium; modest GPU layers or CPU LLM only for cleanup |
| RMS VAD | homemade | FluidAudio Silero VAD / WhisperKit VAD / SpeechDetector |
| OpenAI-shaped JSON | swap cloud/local LLM | Protocol can stay; implementation is local |

### App loop (Wispr Flow UX)

1. **Permissions:** Microphone, Accessibility (for paste into other apps), optionally Input Monitoring.
2. **Hold hotkey** → start `AVAudioEngine` tap, 16 kHz mono, HUD on.
3. **Optional live partials** via streaming ASR (Parakeet EOU or WhisperKit `AudioStreamTranscriber`).
4. **Release** → finalize utterance (VAD / EOU).
5. **Post-process:** strip fillers, apply glossary, optional `TranslationSession`, optional small local LLM for punctuation.
6. **Insert:** Accessibility `AXUIElement` typed/inserted text; fallback clipboard Cmd+V then restore clipboard (this is what Flow documents).
7. **Keep the ASR model warm** for the session (`prepareToAnalyze` / keep `AsrManager` / `WhisperKit` alive). Do not reload per utterance.

### Engine selection (feature flag)

| User need | Engine |
| --- | --- |
| English dictation, lowest latency | FluidAudio Parakeet v2 + EOU streaming |
| Portuguese / multilingual | WhisperKit large-v3 turbo (Core ML) |
| macOS 26, no extra download | SpeechAnalyzer + SpeechTranscriber |
| Meeting-long audio / 99 languages | WhisperKit; or whisper.cpp Core ML encoder as CLI fallback |

Portuguese is **not** in Parakeet v3’s 25 European-language set in FluidAudio’s docs (that set is the NVIDIA Parakeet multilingual European pack). If Portuguese dictation is a first-class requirement, **WhisperKit or Apple SpeechTranscriber is the default**, not Parakeet v3. Verify `SpeechTranscriber.supportedLocales` on the build Mac before betting on Apple’s model.

### Optional local LLM (the “with a local LLM” part)

Wispr-quality output is STT **plus** cleanup (punctuation, “scratch that”, commands). Local options:

- Small instruct GGUF via `llama-server` in an XPC helper (Perssua’s LLM pattern, minus Electron). Keep `-ngl` conservative so ANE STT and Metal LLM do not fight.
- MLX Swift for a tiny cleanup model.
- Skip LLM v1: glossary + regex filler removal is enough for a first native build.

Do not run a 7B–8B chat model in the same process as the HUD if you care about first-token latency of dictation.

### Native worker (if you still want a side process)

Use **XPC**, not HTTP, for a Swift app:

- Main app: hotkeys, HUD, paste.
- XPC service: loads Core ML models, stays alive, receives PCM, returns text.
- Crash of the model process does not kill the menu bar.
- Same isolation idea as Perssua’s “isolated from the Chromium sandbox,” but the macOS primitive.

HTTP `whisper-server` / `argmax-cli serve` is the right worker only if the UI is not Swift (Electron, Python, a webview).

---

## 6. Implementation sketch (native)

### Permissions (`Info.plist`)

- `NSMicrophoneUsageDescription`
- `NSAccessibilityUsageDescription` (plus prompting the user to enable the app in Privacy & Security → Accessibility)

### ASR (FluidAudio batch, after release)

```swift
import FluidAudio

let models = try await AsrModels.downloadAndLoad(version: .v2) // English
let asr = AsrManager(config: .default)
try await asr.configure(models: models)
let result = try await asr.transcribe(samples16kMono, source: .system)
```

### ASR (WhisperKit file / buffer)

```swift
import WhisperKit

let pipe = try await WhisperKit(WhisperKitConfig(model: "large-v3-v20240930_626MB"))
let results = try await pipe.transcribe(audioArray: samples16k)
```

Streaming: `AudioStreamTranscriber.startStreamTranscription()` (mic permission inside).

### ASR (Apple, macOS 26)

Follow the official `SpeechAnalyzer` example: `SpeechTranscriber` → `AssetInventory.assetInstallationRequest` → `AsyncStream<AnalyzerInput>` → `transcriber.results` → `finalizeAndFinish`.

### Translation

```swift
let session = try TranslationSession(installedSource: source, target: target)
let response = try await session.translate(transcript)
```

Or SwiftUI `.translationTask` if you have a settings/HUD view that can own the session.

### whisper.cpp Core ML (only if you embed the C API)

```bash
./models/generate-coreml-model.sh small
cmake -B build -DWHISPER_COREML=1
cmake --build build -j --config Release
```

First ANE compile is slow; cache `*.mlmodelc` in Application Support.

---

## 7. Risks and constraints

- **Apple Silicon only** for ANE. Intel Macs: CPU (and maybe Metal) whisper.cpp, no Neural Engine.
- **Model download size:** Parakeet ~0.4–0.7 GB; Whisper large-v3 turbo Core ML ~0.6–1 GB; Apple Speech assets are system-managed.
- **GPU vs ANE:** Perssua’s Metal+Electron freeze is real. Native app: pin STT to `cpuAndNeuralEngine`; if you add an LLM, cap GPU layers.
- **ANEForge / private Espresso:** faster encoder on paper, App Store and OS-update fragile. Do not ship.
- **Hallucinations:** Whisper on silence invents YouTube-like phrases. Keep VAD; drop segments with high no-speech probability.
- **Paste reliability:** terminals, browsers, and some Electron apps reject synthetic keystrokes. Need AX + clipboard fallback, like Flow.
- **Licenses:** Whisper (MIT), WhisperKit (MIT), FluidAudio (Apache 2.0), Apple Speech/Translation (system frameworks). Bundling ggml/Core ML weights: follow each Hugging Face model card.

---

## 8. Suggested build order

1. SwiftUI menu-bar shell, global hotkey, mic tap, paste-into-frontmost-app.
2. WhisperKit `tiny` in-process to prove the loop (fast download).
3. Swap in WhisperKit large-v3 turbo **or** FluidAudio Parakeet v2 depending on language.
4. Keep the pipeline warm (no per-utterance model load).
5. Apple TranslationSession for local translation.
6. Optional XPC isolation.
7. Optional tiny local LLM for cleanup — only after STT latency is good.
8. Only if you need Electron compatibility: Argmax local server or whisper-server as a worker. That is Perssua’s world, not the native default.

---

## Sources

| Claim | Source |
| --- | --- |
| Perssua local architecture, spawn `whisper-cli`, Metal marker, sliding window, llama-server | [TabNews: rodando IA local no Perssua](https://www.tabnews.com.br/lucasmontano/rodando-ia-local-no-perssua-um-deep-dive-tecnico) |
| Perssua CUDA LLM sidecar (not STT) | [TabNews: Um Build CUDA para o Nosso App](https://www.tabnews.com.br/lucasmontano/um-build-cuda-para-o-nosso-app) / [perssua.com v0.20.0 post](https://perssua.com/pt/blog/perssua-v0200-cuda-build) |
| Perssua product | [perssua.com](https://perssua.com/en) |
| Wispr Flow is cloud-only | [Wispr Flow help: accuracy and limitations](https://docs.wisprflow.ai/articles/4048537120-what-to-expect-from-flow-accuracy-and-known-limitations), [What is Flow?](https://docs.wisprflow.ai/articles/2772472373-what-is-flow) |
| Core ML compute units / Neural Engine | [MLComputeUnits](https://developer.apple.com/documentation/coreml/mlcomputeunits), [cpuAndNeuralEngine](https://developer.apple.com/documentation/coreml/mlcomputeunits/cpuandneuralengine) |
| whisper.cpp Core ML encoder on ANE | [whisper.cpp README, Core ML support](https://github.com/ggml-org/whisper.cpp) |
| whisper.cpp server / stream | [examples/server](https://github.com/ggml-org/whisper.cpp/tree/master/examples/server), README “Real-time audio input example” |
| ANEForge (research, private API) | [whisper.cpp PR #3905](https://github.com/ggml-org/whisper.cpp/pull/3905), [discussion #3903](https://github.com/ggml-org/whisper.cpp/discussions/3903) |
| WhisperKit / Argmax OSS | [argmaxinc/argmax-oss-swift](https://github.com/argmaxinc/argmax-oss-swift) |
| FluidAudio + Parakeet on ANE | [FluidInference/FluidAudio](https://github.com/FluidInference/FluidAudio), [ASR Getting Started](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/ASR/GettingStarted.md) |
| Apple SpeechAnalyzer | [SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer), [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber), [WWDC25 277](https://developer.apple.com/videos/play/wwdc2025/277/) |
| Apple on-device Translation | [Translation](https://developer.apple.com/documentation/translation), [TranslationSession](https://developer.apple.com/documentation/translation/translationsession), [WWDC24 10117](https://developer.apple.com/videos/play/wwdc2024/10117/) |
| mlx-whisper | [ml-explore/mlx-examples/whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper) |

### Not found (stated as a gap)

No public Perssua source code. No later Lucas post that specifies a new STT worker beyond spawn-`whisper-cli` + persistent `llama-server`. If that worker exists, it is likely private / in-app, following the whisper-server keep-alive pattern above.
