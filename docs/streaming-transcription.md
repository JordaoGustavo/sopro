# Reliable streaming speech-to-text for Sopro

Sopro is a hold-fn, paste-once dictation app on local WhisperKit. Naive streaming (decode every ~1.2 s of new slices, lock language on the first window, merge by string suffix) produced mid-word cuts, PT/EN flips, duplicated English restatements, and a truncated ending. Whisper is not a native streaming ASR: it encodes 30 s of audio and emits a language token plus text that stays a *hypothesis* until a later pass agrees. The implementations that work (WhisperKit segment confirmation, WhisperKit eager word-LCP, Macháček Whisper-Streaming) all re-decode a **growing audio buffer** and commit only a **stable prefix in time**, never independent slices merged in string space. For Sopro’s product (one paste at key-up, mixed Portuguese+English), streaming is optional preview; a **final full-buffer pass** is still required for paste quality.

---

## 1. Why naive overlapping-window decode + string merge fails

Whisper is trained on **30-second chunks**. The encoder cannot consume longer audio at once; official long-form transcription shifts the window using predicted timestamps, not independent short slices ([Radford et al., 2022, arXiv:2212.04356](https://arxiv.org/abs/2212.04356), §3.8 / §4.5). Hugging Face’s first-party model card repeats this: Whisper has a 30 s receptive field; independent “chunked” inference (split, transcribe each piece, stitch) is a speed tradeoff and is **up to ~0.5% WER worse** than sequential sliding-window decoding ([openai/whisper-large-v3, “Chunked Long-Form”](https://huggingface.co/openai/whisper-large-v3)).

A 1.2 s *new* slice is not a Whisper window. Typical failures:

| Failure in the Sopro trial | Mechanism in primary sources |
|---|---|
| Mid-word cuts | Content-unaware segmentation splits a word in the middle. Macháček et al. call this the failure mode of “naive” 30 s record-then-process and of simple chunk boundaries ([arXiv:2307.14743](https://arxiv.org/abs/2307.14743), Introduction). Hugging Face’s ASR pipeline exists *because* you must overlap in **time** and **discard stride audio** from the text reconstitution, not concatenate strings ([`AutomaticSpeechRecognitionPipeline.stride_length_s`](https://huggingface.co/docs/transformers/main_classes/pipelines#transformers.AutomaticSpeechRecognitionPipeline)). |
| Language flips per window | Official `transcribe.py` detects language **once**, from up to the **first 30 s**, then locks `decode_options["language"]` for the rest of the file ([openai/whisper `transcribe.py`](https://github.com/openai/whisper/blob/main/whisper/transcribe.py)). A 1 s window is a bad LID sample. Prefilling the wrong language token forces the decoder into that language ([WhisperKit `DecodingOptions.usePrefillPrompt` / `detectLanguage`](file:///Users/jordaogustavo/Documents/workspace/wisperlocal/build/SourcePackages/checkouts/argmax-oss-swift/Sources/WhisperKit/Core/Configurations.swift)). |
| Duplicated English restatement | With a locked English token, the decoder often *re-says* the Portuguese content in English (or vice versa) instead of continuing. That is decoder-conditioned restatement, not a merge bug. Independent windows have no shared time cursor, so string-suffix merge cannot tell “continuation” from “translation of the same audio.” |
| Truncated ending | WhisperKit clips the **end** of each decode window (`windowClipTime`, default 1.0 s) specifically to avoid end-of-window hallucinations (`TranscribeTask` “Prevent hallucinations at the end of the clip by stopping clip seek early”; [`DecodingOptions.windowClipTime`](file:///Users/jordaogustavo/Documents/workspace/wisperlocal/build/SourcePackages/checkouts/argmax-oss-swift/Sources/WhisperKit/Core/Configurations.swift)). Independent last slices lose that tail. Official long-form also needs a **final** window that includes the remainder ([Radford et al. §4.5](https://arxiv.org/abs/2212.04356)). |

String-domain merge (longest common suffix/prefix of words or characters) is the wrong agreement primitive. Liu et al. define LocalAgreement as LCP over **token sequences from consecutive re-decodes of growing source**, then discard the unstable tail ([Liu, Spanakis, Niehues, Interspeech 2020](https://www.isca-archive.org/interspeech_2020/liu20s_interspeech.pdf), eq. 3). WhisperKit’s eager path does the same on **word timings**, not raw strings (`TranscriptionUtilities.findLongestCommonPrefix`).

ggml’s own mic demo is labeled **naive** and samples every 0.5 s over a rolling `--length` buffer ([whisper.cpp `examples/stream/README.md`](https://github.com/ggml-org/whisper.cpp/blob/master/examples/stream/README.md)). OpenAI’s Jong Wook designed `prefix` for “semi-realtime… overlapping windows… every second or so,” with the overlap text as **decoder prefix tokens**, not as a post-hoc string stitch ([openai/whisper discussion #117](https://github.com/openai/whisper/discussions/117)).

**Do not:** decode disjoint or lightly overlapping PCM slices independently, lock language on the first ~1 s, or merge hypotheses by character/word suffix.

---

## 2. What WhisperKit actually implements

WhisperKit ships **two** streaming policies. Neither is “decode the last 1.2 s and append text.”

### 2.1 Segment confirmation (default realtime)

`AudioStreamTranscriber` and WhisperAX `transcribeCurrentBuffer` (non-eager):

1. Grow the **full** mic buffer (`audioProcessor.audioSamples`). Do not slice it into independent files.
2. Wait until **≥ 1 s of new audio** (`nextBufferSeconds > 1`, or WhisperAX `delayInterval`).
3. Optional VAD: `AudioProcessor.isVoiceDetected`; if silent, **skip decode** and sleep 100 ms. A TODO notes silence-buffer purging is unimplemented (WhisperAX `transcribeCurrentBuffer`).
4. Decode the **entire current buffer** with `DecodingOptions.clipTimestamps = [lastConfirmedSegmentEndSeconds]` (`AudioStreamTranscriber.transcribeAudioSamples`). `clipTimestamps` is a **seek** into the same buffer, not a string clip (`DecodingOptions.prepareSeekClips`).
5. If `segments.count > requiredSegmentsForConfirmation`, confirm the prefix `segments.count - N` and keep the last N as `unconfirmedSegments`. Default N = **2** on `AudioStreamTranscriber`; WhisperAX resets N to **2** when a stream starts (property default is 4).
6. Advance `lastConfirmedSegmentEndSeconds` to the last confirmed segment’s `.end` **only if it moved forward**.

Zach Nagengast (maintainer), [WhisperKit #198](https://github.com/argmaxinc/WhisperKit/issues/198): realtime “is looking for a specific amount of confirmations to say that it effectively transcribed some set of audio **without any cutoff in the middle of words**. That is set to 2 segments currently.”

CLI `--stream` uses this actor and prints **Confirmed** vs **Unconfirmed** vs **Current text** (`TranscribeCLI.transcribeStream`).

### 2.2 Eager word-LCP (experimental)

WhisperAX puts this under **Settings → Experimental** (“Eager Streaming Mode… updated more frequently, but with potentially less accurate results”). It requires `wordTimestamps: true` and `textDecoder.supportsWordTimestamps`.

Loop (`transcribeEagerMode` / `testStreamingTimestamps` / CLI `transcribeStreamSimulated`):

1. Still decode the **prefix of the growing buffer** from `0 ..< endSample` (simulated) or the full live buffer.
2. `clipTimestamps = [lastAgreedSeconds]`; `prefixTokens = lastAgreedWords.flatMap { $0.tokens }`.
3. `hypothesisWords = result.allWords.filter { $0.start >= lastAgreedSeconds }`.
4. `commonPrefix = findLongestCommonPrefix(prevWords, hypothesisWords)` — equality is `word.normalized`, not raw spelling.
5. If `commonPrefix.count >= tokenConfirmationsNeeded` (default 2; UI “Token Confirmations”), commit `commonPrefix` **minus** the last N words; set `lastAgreedSeconds` to the first of those trailing N words.
6. Hypothesis UI = `lastAgreedWords + findLongestDifferentSuffix(...)`.
7. On stop, `finalizeText()` **promotes hypothesis into confirmed**. That is a live-caption flush, not a quality guarantee.

Argmax’s paper states they applied LocalAgreement to Whisper, producing dual streams: **confirmed** (stable) and **hypothesis** (may correct as more audio arrives) ([Durmus et al., “WhisperKit…”, arXiv:2507.10860](https://arxiv.org/pdf/2507.10860), §2). Same policy as Macháček Whisper-Streaming ([arXiv:2307.14743](https://arxiv.org/abs/2307.14743)).

Issue [#111](https://github.com/argmaxinc/WhisperKit/issues/111) (Atila Orhon): eager mode “relies on confirming the currently predicted text tokens with **at least 1 redundant historical prediction**.” Trivial spelling variants (`gonna` vs `going to`) **block** confirmation. That is worse across PT/EN (`versão` vs `version`).

### 2.3 Buffer growth (the #198 problem)

Every pass re-encodes from `clipTimestamps` to **now** on the **untrimmed** buffer. After 20–30 min, speed collapses and text stays unconfirmed ([#198](https://github.com/argmaxinc/WhisperKit/issues/198)). Nagengast: dropping audio is planned, but **word timestamps must stay accurate**; cutting the buffer changes t=0, so `clipTimestamps` / seek **must be reset**. Until then, eager mode stays experimental. WhisperAX even comments `// TODO: Implement silence buffer purging`.

`AudioLoadingMode.incremental` (file streaming from disk) is a **different** API and **rejects** `clipTimestamps` (`WhisperKit.transcribeFileStream`). Do not confuse it with mic streaming.

### 2.4 VAD skip vs VAD chunking

- **Skip:** `AudioStreamTranscriber.useVAD` — don’t call transcribe on silence.
- **Chunking:** `chunkingStrategy: .vad` splits long **offline** audio at voice activity, then transcribes chunks (WhisperKit `transcribe(audioArray:)`). Eager mode forces `ChunkingStrategy.none`.
- faster-whisper / whisperX use Silero (or pyannote) to **cut silence and merge speech into ≤30 s chunks** *before* Whisper, with padding — time-domain segmentation, not string merge ([faster-whisper README “VAD filter”](https://github.com/SYSTRAN/faster-whisper); [faster_whisper/vad.py](https://github.com/SYSTRAN/faster-whisper/blob/master/faster_whisper/vad.py); [whisperX `asr.py` `merge_chunks` / `chunk_size` default 30](https://github.com/m-bain/whisperX/blob/main/whisperx/asr.py)). Sopro’s `SpeechSegmenter` is an energy analogue of that **for the final utterance**, not for 1.2 s streaming slices.

---

## 3. Confirmed vs hypothesis — never paste hypothesis

From the Argmax paper ([arXiv:2507.10860](https://arxiv.org/pdf/2507.10860)): until the decoder emits end-of-transcript, tokens are **hypothesis text** and “are subject to change”; the audio cursor cannot move. LocalAgreement commits the LCP and moves the cursor to the end of the last stable token.

WhisperAX renders confirmed in bold and hypothesis/unconfirmed in **gray**. `finalizeText()` on stop copies hypothesis → confirmed because the utterance ended, not because it became more correct.

**For Sopro, paste (Cmd+V / AX) is a commit the user cannot unsee.** Pasting hypothesis reproduces the trial transcript: mid-word fragments, language flips, duplicated restatements. Confirmed text is the only stream that may ever be inserted. Even confirmed text can be worse than a **full offline pass** of the same buffer (Macháček: streaming WER is ~2% worse than offline EN/DE at 1 s `MinChunkSize`, ~6% worse for Czech; [arXiv:2307.14743](https://arxiv.org/abs/2307.14743), Results).

Sketch of the confirmation rule (not Sopro code):

```
// Growing buffer B[0..<now]; seek = lastConfirmedEnd
result = transcribe(B, clipTimestamps: [seek], wordTimestamps: true)
hyp = words with start >= seek
prefix = LCP(prevHyp, hyp)          // time-aligned words, not raw strings
if prefix.count > N {
  commit prefix.dropLast(N)         // confirmed
  seek = prefix.suffix(N).first.start
}
prevHyp = hyp
// on key-up: do NOT paste hyp; run a full-buffer decode and paste that
```

---

## 4. Conditions for reliable streaming

1. **Word timestamps** for the eager/LCP path (`DecodingOptions.wordTimestamps = true`). Segment confirmation can use segment `.end` instead, at coarser latency ([#198](https://github.com/argmaxinc/WhisperKit/issues/198)).
2. **Agreement across consecutive passes** of a **growing** source (LocalAgreement-2 is the default in IWSLT 2022 CUNI-KIT and Whisper-Streaming; Liu et al. 2020). One pass is never enough to confirm.
3. **Do not slice audio independently.** Overlap/seek in the **time domain**: `clipTimestamps`, HF `stride_length_s` (discarded from output), whisper.cpp `--keep_ms` overlap of PCM. Hugging Face: stride “enables the model to *see* more context… the pipeline **discards the stride bits** at the end” ([pipeline docs](https://huggingface.co/docs/transformers/main_classes/pipelines#transformers.AutomaticSpeechRecognitionPipeline)).
4. **Do not lock language on ~1 s.** Official LID uses up to 30 s ([`transcribe.py`](https://github.com/openai/whisper/blob/main/whisper/transcribe.py); [`detect_language`](https://github.com/openai/whisper/blob/main/whisper/decoding.py)). WhisperKit tests: `usePrefillPrompt: true, detectLanguage: false` defaults to **en** even on Spanish/Japanese audio (`UnitTests` language-detection cases).
5. **Keep a trailing unconfirmed tail** (segments or last N words) so the model is never forced to commit a word whose right context has not arrived (Liu “partial hypothesis selection”; Nagengast “without cutoff in the middle of words”).
6. **Final window / full pass** after speech ends. whisper.cpp’s proposed resumable API makes this explicit: `finalize=true` flushes the trailing &lt;30 s window with batch-equivalent padding, “at full model quality, and without the re-decode overhead of the sliding-window `stream` example” ([ggml-org/whisper.cpp#3869](https://github.com/ggml-org/whisper.cpp/pull/3869), still an open PR — cited as design, not as a shipping API).

---

## 5. Code-switching (PT + EN in one utterance)

Whisper’s decoder is a **multilingual, multitask** seq2seq with **one language token** after `<|startoftranscript|>` ([Radford et al.](https://arxiv.org/abs/2212.04356); [OpenAI Whisper announcement](https://openai.com/index/whisper/)). LID is a classification over language tokens on the current 30 s mel ([`detect_language`](https://github.com/openai/whisper/blob/main/whisper/decoding.py)). There is no first-party per-word language stream.

Consequences for mixed PT/EN:

- Short windows vote the **dominant** language of that slice. Prefill then **forces** the rest of the decode. That is the restatement pattern in the Sopro trial.
- Hugging Face: “Whisper predicts the language of the source audio automatically. If the source audio language is known a-priori, it can be passed…” — one language per generate call ([whisper-large-v3 card](https://huggingface.co/openai/whisper-large-v3)).
- Academic work treats zero-shot Whisper as **weak on code-switch** and adds LID losses or CS fine-tunes (e.g. [ACM 2024, Spanish–English CS](https://doi.org/10.1145/3640794.3665579): ASR systems “designed with the assumption of transcribing a single language at a time”; [SEAME Mandarin–English adaptation, arXiv:2311.17382](https://arxiv.org/pdf/2311.17382)). Those are not Sopro shipping options; they explain why vanilla streaming CS is hard.
- Whisper LID itself is not SOTA (Fleurs: 80.3% on overlapping languages; [Radford et al. Table 5](https://arxiv.org/abs/2212.04356)).

**Can Whisper stream mixed PT+EN in one utterance?** It can emit mixed tokens **if** the language token is not forced to the wrong side and the window contains both languages with enough context. Primary sources do **not** claim reliable intra-utterance CS streaming. What breaks: 1 s LID lock, English-only models (`*.en`), `usePrefillPrompt` without `detectLanguage`, and confirming LCP across a language flip (`versão` ≠ `version` under `word.normalized`).

Sopro’s **current** non-streaming path is closer to the literature than the failed stream: energy VAD chunks (`SpeechSegmenter.chunks`), LID per chunk with hysteresis (`whisperResolveLanguage`, hold previous unless +0.28), `detectLanguage: true` when there is a single chunk (`WhisperService.transcribe`). That is time-domain language switching, not string merge.

---

## 6. Paste-at-end dictation vs live captions

These are different products.

| | Live captions | Sopro / Wispr-style dictation |
|---|---|---|
| Output | Tokens appear while speaking; flicker is OK if styled as hypothesis | **One paste** at key-up |
| Cost of error | User rereads | User’s email/code is wrong |
| Right tool | LocalAgreement + dual streams | Full-buffer (or sequential 30 s) decode of the **finished** utterance |

Hugging Face, quoting the Whisper authors: models “cannot be used for real-time transcription out of the box” — others may build *near*-real-time on top ([whisper-large-v3 “Broader Implications”](https://huggingface.co/openai/whisper-large-v3)). Macháček: streaming is for live captioning; offline is the quality ceiling ([arXiv:2307.14743](https://arxiv.org/abs/2307.14743)).

**First-party product statements (no inferred internals):**

- **Wispr Flow** (same UX class as Sopro): “Does Flow show my words on screen while I'm talking? **No.** Flow captures audio while you hold the hotkey, then transcribes and pastes the finished text on release. **That full-context approach** lets Flow clean up filler words, punctuation, and self-corrections.” Cloud-only. ([Wispr Flow Help Center](https://docs.wisprflow.ai/articles/2772472373-what-is-flow))
- **Superwhisper:** live “Realtime Transcription… words appear on screen as you speak” is documented as **Nova (Cloud) only**. Local Whisper models are file/utterance transcription via whisper.cpp. A changelog later mentions Parakeet realtime offline; that is a different model family, not local Whisper. ([Superwhisper realtime docs](https://superwhisper.com/docs/common-issues/realtime); [changelog](https://superwhisper.com/changelog))
- **MacWhisper:** Dictation/Global is record-then-transcribe into a field. CLI `--stream` means “print segments live as they **finalize**” on **local** engines, and “has no effect” for cloud engines that return one final result. ([MacWhisper CLI docs](https://docs.macwhisper.com/article/57-macwhisper-command-line-tool))

**Speculative full-decode / decode-ahead:** re-run Whisper on the **whole buffer so far** (or from last confirmed seek to now) while the key is held. That is what WhisperKit already does. It is *not* “true streaming” (token-synchronous ASR). Use it only for a **preview**. When the user releases fn, quality-critical paste should be a **final full-pass** (Sopro’s current `WhisperService.transcribe` on the captured samples), optionally replacing any preview. A final pass is required when: mixed language, last 1 s of audio, any confirmation tail still gray, or any VAD/windowClip truncation.

Argmax’s **open-source** README `--stream` is the mic loop above. **Output streaming** on the local HTTP server is SSE of an **already-complete file** decode, not mic ASR ([argmax-oss-swift README](https://github.com/argmaxinc/argmax-oss-swift)). Real-time-with-speakers is advertised on **Argmax Pro**, not OSS.

---

## 7. Ranked options if Sopro tries again

### A — Recommended: keep paste-at-end; optional decode-ahead preview (best quality, mixed language)

- Hold fn: accumulate PCM (already the product).
- Optional: run WhisperKit on the **growing full buffer** with `detectLanguage: true` / `language: nil` (never lock on first second). Show text only as **preview**.
- Key-up: **one** `kit.transcribe(audioArray:)` of the voiced span (`TranscriptionInput.slice` + current `SpeechSegmenter` + per-chunk LID). **Paste that.** Discard preview.
- APIs: `WhisperKit.transcribe(audioArray:decodeOptions:)`, `DecodingOptions(detectLanguage: true, usePrefillPrompt: true)` for unknown language, `windowClipTime` small (Sopro already uses 0.2). Do **not** use `AudioStreamTranscriber` for the paste.
- Tradeoff: paste latency = one offline decode of the utterance (seconds, not tokens). Matches Wispr Flow’s stated full-context rationale. Best PT/EN.

### B — OSS segment confirmation, paste confirmed-only + mandatory final pass

- `AudioStreamTranscriber` or copy WhisperAX non-eager loop.
- `requiredSegmentsForConfirmation ≥ 2` (do not set 1 except as a latency experiment; Nagengast warns of mid-word cuts).
- `clipTimestamps` from `lastConfirmedSegmentEndSeconds`.
- Never paste `unconfirmedSegments` or `currentText`.
- On key-up: always re-decode the **full** buffer (or at least the unconfirmed tail + 1 s overlap) and paste the offline result.
- Tradeoff: preview can lag by ~2 segments; buffer grows (#198) — Sopro utterances are short, so this is likely fine. Mixed language still needs no 1 s lock.

### C — Eager word-LCP (lowest caption latency, highest CS risk)

- `wordTimestamps: true`, `findLongestCommonPrefix`, `tokenConfirmationsNeeded ≥ 2`, `prefixTokens` from agreed words.
- Treat as **experimental** (WhisperAX label; #198). Do not drop audio without remapping seek.
- Confirmation will stall on PT/EN near-paraphrases (#111).
- Still require a final full-pass before paste.
- Tradeoff: faster gray text, worse mixed-language confirmation.

### D — Do not revive

Independent 1.2 s slices + language lock + string suffix merge. Already falsified on a single mixed sentence.

**Must not do (any option):** paste hypothesis; `clipTimestamps` with incremental file loading; `*.en` models for PT; `usePrefillPrompt: true` + `detectLanguage: false` without a trusted language; confirm on one decode; merge in string space; reset `lastConfirmedSegmentEndSeconds` without resetting the sample clock.

---

## 8. Open risks

- **Eager mode is experimental** (WhisperAX Experimental section; Nagengast in #198). Word-timestamp accuracy is a hard dependency.
- **Timestamp drift if dropping audio:** seek/`clipTimestamps` are buffer-relative. Purge without rewriting `lastAgreedSeconds` / `lastConfirmedSegmentEndSeconds` duplicates or drops speech (#198).
- **Bilingual / CS:** one language token per window; LID is mediocre; LCP breaks on restatement. No first-party CS streaming recipe.
- **Hypothesis flicker** hurts trust if shown as final (Argmax paper). Fine for gray preview; fatal for paste.
- **windowClipTime** hides the last ~0.2–1.0 s until a later window or a final pass (`TranscribeTask`).
- **whisper.cpp resumable API** ([#3869](https://github.com/ggml-org/whisper.cpp/pull/3869)) is the right *shape* (append PCM, decode committed windows, `finalize` the tail) but is an **open PR**, not ggml trunk. Sopro should not switch engines for this.
- **Argmax Pro** claims real-time+speakers; OSS does not. Don’t assume Pro behavior in WhisperKit OSS.

---

## Recommendation for Sopro

Streaming **não é o caminho certo para o texto que o Sopro cola**. O produto é hold-fn → um paste. Isso é o mesmo contrato que a Wispr Flow documenta: áudio completo no soltar a tecla, para ter pontuação, autocorreção e contexto. Whisper, no paper e no card da Hugging Face, não é ASR em tempo real; o teto de qualidade é o decode **offline** do buffer.

O experimento com fatias de 1.2 s falhou pelos motivos certos: corte no domínio do **texto**, LID no primeiro segundo, e janelas independentes. WhisperKit de verdade **redecodifica o buffer que cresce** e só confirma prefixo estável no **tempo** (`clipTimestamps` + segmentos, ou LCP de `WordTiming`). Hipótese (cinza, `unconfirmedSegments`, `hypothesisText`) **nunca** pode ir para Cmd+V / AX.

Se voltarmos a “streamar”, a ordem é:

1. **Opção A (padrão):** preview opcional no buffer inteiro; no key-up, o pipeline atual (`WhisperService.transcribe` + `SpeechSegmenter` + LID por chunk). Colar só o resultado final.
2. **Opção B** só se quisermos texto cinza/confirmado na UI *durante* o hold, ainda com **passada final** obrigatória. Usar `AudioStreamTranscriber` / loop WhisperAX **não-eager**, `requiredSegmentsForConfirmation = 2`, sem lock de idioma em 1 s.
3. **Opção C (eager)** só como experimento de latência, ciente de que é Experimental e pior em PT/EN.

Não reimplementar merge por sufixo de string. Não fatiar PCM como se fosse o contexto de 30 s do Whisper. Não promover hipótese a paste.
