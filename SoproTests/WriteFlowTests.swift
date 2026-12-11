import AppKit
import AVFoundation
import Foundation

@main
struct WriteFlowTests {
    static func main() async {
        var failed = 0

        failed += await check("clipboard still holds dictation at 400ms") {
            await clipboardStillHoldsDictationAfterSlowPaste()
        }
        failed += await check("does not restore over a newer copy") {
            doesNotRestoreOverNewerCopy()
        }
        failed += await check("fit: continues mid-sentence in lowercase with a space") {
            InsertionFit.apply("Send it tomorrow.", around: CaretSurroundings(before: "Hey team, please", after: ""))
                == " send it tomorrow."
        }
        failed += await check("fit: capitalizes after a period") {
            InsertionFit.apply("vamos marcar.", around: CaretSurroundings(before: "Feito. ", after: ""))
                == "Vamos marcar."
        }
        failed += await check("fit: drops period and pads when text follows") {
            InsertionFit.apply("The new board.", around: CaretSurroundings(before: "Check ", after: "today"))
                == "the new board "
        }
        failed += await check("fit: keeps I, acronyms and dictionary names") {
            InsertionFit.apply("I think so", around: CaretSurroundings(before: "and", after: "")) == " I think so"
                && InsertionFit.apply("API down", around: CaretSurroundings(before: "the", after: "")) == " API down"
                && InsertionFit.apply("Jordão said", around: CaretSurroundings(before: "so", after: ""), keepCase: ["Jordão"])
                    == " Jordão said"
        }
        failed += await check("fit: no space after an opening paren, none before a comma") {
            InsertionFit.apply("Maybe", around: CaretSurroundings(before: "(", after: ", ok)")) == "maybe"
        }
        failed += await check("fit: empty field is left alone") {
            InsertionFit.apply("Hello there.", around: CaretSurroundings(before: "", after: "")) == "Hello there."
        }
        failed += await check("fit: chat drops the final period of one sentence") {
            InsertionFit.apply("Sounds good.", around: nil, style: .chat) == "Sounds good"
                && InsertionFit.apply("Done. See you.", around: nil, style: .chat) == "Done. See you."
        }
        failed += await check("deadline: Perssua bounds") {
            Deadline.transcription(forSamples: 16_000) == 30
                && Deadline.transcription(forSamples: 16_000 * 4) == 60
                && Deadline.transcription(forSamples: 16_000 * 60) == 120
        }
        failed += await check("deadline: expires on a decode that ignores cancellation") {
            let started = Date()
            do {
                _ = try await Deadline.run(seconds: 0.1) {
                    Thread.sleep(forTimeInterval: 1)
                    return 1
                }
                return false
            } catch is Deadline.Expired {
                return Date().timeIntervalSince(started) < 0.5
            } catch {
                return false
            }
        }
        failed += await check("silero: real speech is found, loud fan noise is not") {
            let env = ProcessInfo.processInfo.environment
            guard let modelPath = env["SOPRO_SILERO_MODEL"], let wav = env["SOPRO_SPEECH_WAV"],
                  let speech = readWav(wav) else { return false }
            let vad = SileroVAD(modelURL: URL(fileURLWithPath: modelPath))
            let fan = noise(seconds: 1.0, rms: 0.03)
            guard let frames = vad.voicedFrames(fan + speech + fan, frameSamples: 320) else { return false }
            let fanVoiced = frames.prefix(50).filter { $0 }.count
            let speechFrames = frames[50..<(50 + speech.count / 320)]
            let speechVoiced = Double(speechFrames.filter { $0 }.count) / Double(speechFrames.count)
            return vad.isAvailable && fanVoiced == 0 && speechVoiced > 0.7
        }
        failed += await check("silero: growing buffer reuses state and matches a fresh run") {
            let env = ProcessInfo.processInfo.environment
            guard let modelPath = env["SOPRO_SILERO_MODEL"], let wav = env["SOPRO_SPEECH_WAV"],
                  let speech = readWav(wav) else { return false }
            let url = URL(fileURLWithPath: modelPath)
            let growing = SileroVAD(modelURL: url)
            _ = growing.probabilities(Array(speech.prefix(speech.count / 2)))
            let incremental = growing.probabilities(speech)
            let fresh = SileroVAD(modelURL: url).probabilities(speech)
            return incremental != nil && incremental == fresh
        }
        failed += await check("silero: a missing model falls back cleanly") {
            SileroVAD(modelURL: nil).probabilities([0, 0, 0]) == nil
        }
        failed += await check("vad: speech over a fan is found, the fan alone is not") {
            let fan = noise(seconds: 1.5, rms: 0.012)
            let speech = sine(seconds: 1.0, rms: 0.08)
            let frames = VoiceActivity.voicedFrames(fan + speech + fan)
            let fanFrames = frames.prefix(70).filter { $0 }.count
            let speechFrames = frames[75..<125].filter { $0 }.count
            return fanFrames == 0 && speechFrames >= 45
        }
        failed += await check("vad: quiet speaker in a quiet room is heard") {
            let room = noise(seconds: 1.0, rms: 0.0008)
            let frames = VoiceActivity.voicedFrames(room + sine(seconds: 1.0, rms: 0.0045) + room)
            return frames[55..<95].filter { $0 }.count >= 35
        }
        failed += await check("snippets: whole utterance only, punctuation and accents ignored") {
            let entries = Snippets.parse("meu email = jo@x.com\nendereço = Rua A\\nSP\nbroken line")
            return entries.count == 2
                && Snippets.match("Meu e-mail.", in: entries) == nil
                && Snippets.match("Meu email.", in: entries) == "jo@x.com"
                && Snippets.match("Endereco!", in: entries) == "Rua A\nSP"
                && Snippets.match("mande meu email", in: entries) == nil
        }
        failed += await check("learning: drops stopwords and short words") {
            LearningFilter.keep(["que", "The", "ok", "Kubernetes", "Jordão"]) == ["Kubernetes", "Jordão"]
        }
        failed += await check("screen context: title and tail of text") {
            ScreenContext.make(windowTitle: "Jira – SOP-12", before: "talk to Maria") ==
                "Window: Jira – SOP-12\nText before the cursor: talk to Maria"
                && ScreenContext.make(windowTitle: nil, before: "  ") == nil
        }
        failed += await check("history: records, edits, lists newest first") {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("sopro-history-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: url) }
            let history = DictationHistory(url: url)
            let first = history.record(app: "Slack", language: "pt", raw: "a", cleaned: "A", pasted: "A", latencyMs: 300)
            history.record(app: "Mail", language: "en", raw: "b", cleaned: "B", pasted: "B.", latencyMs: 400)
            if let first { history.setEdited("A!", for: first) }
            let entries = history.recent()
            return entries.count == 2 && entries[0].pasted == "B." && entries[1].edited == "A!"
                && entries[1].app == "Slack"
        }
        failed += await check("keeps a real Portuguese sentence") {
            TranscriptCleaner.clean("  olá, vamos marcar a reunião às três  ") == "Olá, vamos marcar a reunião às três"
        }
        failed += await check("does not wipe a short real utterance") {
            TranscriptCleaner.clean("pode ser") == "Pode ser"
        }
        failed += await check("drops youtube leftover, not the whole line") {
            let cleaned = TranscriptCleaner.clean("marca a reunião thanks for watching")
            return cleaned.localizedCaseInsensitiveContains("marca a reunião")
                && !cleaned.localizedCaseInsensitiveContains("thanks for watching")
        }
        failed += await check("speech gate hears quiet voice") {
            SpeechGate.hasVoice(sine(seconds: 0.6, rms: 0.007))
        }
        failed += await check("speech gate rejects silence") {
            !SpeechGate.hasVoice(Array(repeating: 0, count: 16_000))
        }
        failed += await check("a 5s utterance stays one chunk") {
            SpeechSegmenter.chunks(in: sine(seconds: 5, rms: 0.04)).count == 1
        }
        failed += await check("trims silence around a long sentence") {
            var audio = Array(repeating: Float(0), count: 32_000)
            audio += sine(seconds: 4, rms: 0.04)
            audio += Array(repeating: Float(0), count: 32_000)
            let slice = TranscriptionInput.slice(from: audio)
            let duration = Double(slice.count) / 16_000
            // 0.4 s lead + 0.8 s tail around 4 s of speech: room for soft first/last words.
            return duration > 3.6 && duration < 5.4
        }
        failed += await check("a clause pause does not split a sentence") {
            var audio = sine(seconds: 2.2, rms: 0.04)
            audio += Array(repeating: Float(0), count: 8_000)
            audio += sine(seconds: 2.2, rms: 0.04)
            return SpeechSegmenter.chunks(in: audio).count == 1
        }
        failed += await check("finds quiet speech inside silence") {
            var audio = Array(repeating: Float(0), count: 16_000)
            audio += sine(seconds: 1.2, rms: 0.007)
            audio += Array(repeating: Float(0), count: 16_000)
            guard let span = SpeechSegmenter.voicedSpan(in: audio) else { return false }
            return span.lowerBound > 8_000 && span.upperBound < audio.count - 2_000
        }
        failed += await check("keeps a half-second of tail after the last loud frame") {
            var audio = sine(seconds: 2, rms: 0.04)
            audio += sine(seconds: 0.35, rms: 0.007)
            audio += Array(repeating: Float(0), count: 16_000)
            guard let span = SpeechSegmenter.voicedSpan(in: audio) else { return false }
            return span.upperBound > Int(2.4 * 16_000)
        }
        failed += await check("decode stays greedy so fallbacks cannot invent salad") {
            TranscriptionPolicy.temperatureFallbackCount == 0
                && TranscriptionPolicy.previewFallbackCount == 0
        }
        failed += await check("decode rejects weak first tokens") {
            TranscriptionPolicy.firstTokenLogProbThreshold >= -1.2
        }
        failed += await check("decode clips more of the padded window tail") {
            TranscriptionPolicy.windowClipTime >= 0.5
        }
        failed += await check("strips glue from a function-word salad and keeps the keywords") {
            let cleaned = TranscriptCleaner.clean(
                "To in was doing the like the validation flow and us with the at their home screen And from another with WhatsApp he sent the message uh other form We... ...we And I only and know things he's a money issues"
            )
            return cleaned.localizedCaseInsensitiveContains("validation flow")
                && cleaned.localizedCaseInsensitiveContains("home screen")
                && cleaned.localizedCaseInsensitiveContains("WhatsApp")
                && cleaned.localizedCaseInsensitiveContains("money issues")
                && !cleaned.localizedCaseInsensitiveContains("To in was doing")
                && !cleaned.localizedCaseInsensitiveContains("us with the at their")
        }
        failed += await check("cleans salad after bilingual chunks are joined") {
            let chunk1 = TranscriptCleaner.clean("To in was doing the like the validation flow", capitalize: true)
            let chunk2 = TranscriptCleaner.clean("and us with the at their home screen", capitalize: false)
            let joined = TranscriptCleaner.clean([chunk1, chunk2].filter { !$0.isEmpty }.joined(separator: " "))
            return joined.localizedCaseInsensitiveContains("validation flow")
                && joined.localizedCaseInsensitiveContains("home screen")
                && !joined.localizedCaseInsensitiveContains("To in was")
        }
        failed += await check("drops glue-only speech") {
            TranscriptCleaner.clean("and us with the at their like the").isEmpty
        }
        failed += await check("bilingual chunks cover every sample, pauses included") {
            let chunks = [SpeechSegmenter.Chunk(start: 6_000, end: 70_000), SpeechSegmenter.Chunk(start: 100_000, end: 160_000)]
            let covered = SpeechSegmenter.covering(chunks, total: 170_000)
            return covered.count == 2
                && covered[0].start == 0 && covered[0].end == 85_000
                && covered[1].start == 85_000 && covered[1].end == 170_000
        }
        failed += await check("force-split overlap is kept as is") {
            let chunks = [SpeechSegmenter.Chunk(start: 0, end: 100_000), SpeechSegmenter.Chunk(start: 93_600, end: 150_000)]
            let covered = SpeechSegmenter.covering(chunks, total: 150_000)
            return covered[0].end == 100_000 && covered[1].start == 93_600
        }
        failed += await check("keeps a real question with a six-word glue run") {
            let text = "Okay, do we have more changes or fixes that we can do in our project?"
            return !TranscriptCleaner.isWordSalad(text)
                && TranscriptCleaner.shouldKeepSegment(text: text, avgLogprob: -0.06, compressionRatio: 1.31)
                && TranscriptCleaner.clean(text).hasSuffix("do in our project?")
        }
        failed += await check("keeps English function-word runs from real speech") {
            TranscriptCleaner.clean("Explain to me what is this Silero model")
                == "Explain to me what is this Silero model"
                && TranscriptCleaner.clean("how this is the new version have you changed")
                    == "How this is the new version have you changed"
                && TranscriptCleaner.clean("I want to do it in the morning")
                    == "I want to do it in the morning"
        }
        failed += await check("keeps a real English sentence about the same topic") {
            TranscriptCleaner.clean("Let's look at the validation flow on the home screen")
                == "Let's look at the validation flow on the home screen"
        }
        failed += await check("keeps casual English filler") {
            !TranscriptCleaner.clean("so I was going to the store and I was like wait a minute").isEmpty
        }
        failed += await check("keeps a real Portuguese sentence with tipo assim") {
            TranscriptCleaner.clean("então eu estava fazendo tipo assim o fluxo de validação na tela inicial")
                .localizedCaseInsensitiveContains("fluxo de validação")
        }
        failed += await check("drops a glue-only segment even when confident") {
            !TranscriptCleaner.shouldKeepSegment(
                text: "and us with the at their",
                avgLogprob: -0.2,
                compressionRatio: 1.1
            )
        }
        failed += await check("keeps a confident real segment") {
            TranscriptCleaner.shouldKeepSegment(
                text: "marca a reunião às três",
                avgLogprob: -0.21,
                compressionRatio: 1.4
            )
        }
        failed += await check("decode-ahead waits for 1s of new audio") {
            !DecodeAheadPolicy.shouldDecode(lastDecodedCount: 0, total: 8_000)
        }
        failed += await check("decode-ahead runs on a growing full buffer") {
            DecodeAheadPolicy.shouldDecode(lastDecodedCount: 0, total: 16_000)
                && DecodeAheadPolicy.shouldDecode(lastDecodedCount: 16_000, total: 32_000)
                && !DecodeAheadPolicy.shouldDecode(lastDecodedCount: 16_000, total: 20_000)
        }
        failed += await check("collapses a pause hallucination loop") {
            let loop = Array(repeating: "O que é?", count: 20).joined(separator: " ")
            let raw = "Quando eu dou uma pausa, ele está colocando. \(loop)"
            let cleaned = TranscriptCleaner.clean(raw)
            let repeats = cleaned.components(separatedBy: "O que é").count - 1
            return cleaned.localizedCaseInsensitiveContains("Quando eu dou uma pausa")
                && repeats == 1
        }
        failed += await check("does not treat a normal sentence as a loop") {
            !TranscriptCleaner.isRunawayRepetition("Estamos aqui com a nova versão que faz o streaming")
        }
        failed += await check("detects a runaway pause loop") {
            TranscriptCleaner.isRunawayRepetition(
                Array(repeating: "O que é?", count: 8).joined(separator: " ")
            )
        }
        failed += await check("reuses preview when less than 1s arrived") {
            DecodeAheadPolicy.shouldReuse(decodedCount: 80_000, total: 88_000, hasText: true)
        }
        failed += await check("does not reuse an empty or stale preview") {
            !DecodeAheadPolicy.shouldReuse(decodedCount: 80_000, total: 96_000, hasText: true)
                && !DecodeAheadPolicy.shouldReuse(decodedCount: 80_000, total: 88_000, hasText: false)
                && !DecodeAheadPolicy.shouldReuse(decodedCount: 0, total: 8_000, hasText: true)
        }
        failed += await check("reuses a bilingual preview when less than 1s arrived") {
            DecodeAheadPolicy.shouldReuse(
                decodedCount: 80_000,
                total: 88_000,
                hasText: true,
                mixedLanguages: true
            )
        }
        failed += await check("final pass does not skip a trailing word") {
            !DecodeAheadPolicy.shouldReuseFinal(
                decodedCount: 80_000,
                total: 88_000,
                hasText: true
            )
        }
        failed += await check("final pass may reuse if only a few frames arrived") {
            DecodeAheadPolicy.shouldReuseFinal(
                decodedCount: 80_000,
                total: 81_000,
                hasText: true
            )
        }
        failed += await check("does not paste a divergent final after the preview") {
            TranscriptFollowUp.extraToInsert(
                preview: "Nova ideia no board",
                final: "New idea. Items, King."
            ) == nil
        }
        failed += await check("pastes only the tail the preview missed") {
            TranscriptFollowUp.extraToInsert(
                preview: "There's the original Confluence page",
                final: "There's the original Confluence page. It's not right."
            ) == "It's not right."
        }
        failed += await check("appends iOS when the preview cut the ending") {
            TranscriptFollowUp.extraToInsert(
                preview: "want to add a notification bed like",
                final: "want to add a notification bed like iOS"
            ) == "iOS"
        }
        failed += await check("appends a missed tail after get becomes gets") {
            TranscriptFollowUp.extraToInsert(
                preview: "the canvas get an update like",
                final: "the canvas gets an update. like iOS"
            ) == "iOS"
        }
        failed += await check("cleanup may punctuate and fix gets without rewriting") {
            let raw = "Trying the new version I want a new feature tracking the items on the canvas so after a sync on the connectors thread the message the Jira card or the Confluence page that we are tracking the canvas get an update I want you to add a notification badge like the iOS app style badge on the corner"
            let cleaned = "Trying the new version. I want a new feature tracking the items on the canvas, so after a sync on the connectors thread, the message, the Jira card, or the Confluence page that we are tracking the canvas gets an update. I want you to add a notification badge like the iOS app style badge on the corner."
            return CleanupGuard.isLightEdit(original: raw, cleaned: cleaned)
        }
        failed += await check("cleanup rejects a meaning rewrite") {
            !CleanupGuard.isLightEdit(
                original: "I want a new idea on the canvas",
                cleaned: "Ship a brand new roadmap for the board"
            )
        }
        failed += await check("cleanup allows a close spelling fix") {
            CleanupGuard.isLightEdit(
                original: "Hello my friend, I'm triing the new version",
                cleaned: "Hello my friend, I'm trying the new version"
            )
        }
        failed += await check("spell checker fixes triing") {
            SpellCorrector.apply(
                "Hello my friend, I'm triing the new version",
                languageCodes: ["en"]
            ).localizedCaseInsensitiveContains("trying")
        }
        failed += await check("cleanup keeps like the iOS app") {
            CleanupGuard.isLightEdit(
                original: "add a notification badge like the iOS app style badge on the corner",
                cleaned: "Add a notification badge like the iOS app style badge on the corner."
            )
        }
        failed += await check("replace upgrades punctuation in the same field") {
            DictationReplace.updatedField(
                current: "Trying the new version I want a new feature",
                original: "Trying the new version I want a new feature",
                cleaned: "Trying the new version. I want a new feature."
            ) == "Trying the new version. I want a new feature."
        }
        failed += await check("replace does not clobber a user edit") {
            DictationReplace.updatedField(
                current: "something else entirely",
                original: "Trying the new version I want a new feature",
                cleaned: "Trying the new version. I want a new feature."
            ) == nil
        }
        failed += await check("replace keeps text the user typed after the paste") {
            DictationReplace.updatedField(
                current: "Trying the new version I want a new feature please",
                original: "Trying the new version I want a new feature",
                cleaned: "Trying the new version. I want a new feature."
            ) == "Trying the new version. I want a new feature. please"
        }
        failed += await check("strips a cleanup label but keeps spoken original text") {
            let labeled = TranscriptCleaner.stripRefinerChrome("Original text:\nAnd please, we are creating the link.")
            let spoken = TranscriptCleaner.stripRefinerChrome(
                "I want the board to click in the card. Original text. And please, we are creating the link."
            )
            return labeled.localizedCaseInsensitiveContains("creating the link")
                && !labeled.lowercased().hasPrefix("original text")
                && spoken.localizedCaseInsensitiveContains("Original text")
                && spoken.localizedCaseInsensitiveContains("click in the card")
        }
        failed += await check("keeps original text when it is part of the sentence") {
            TranscriptCleaner.stripRefinerChrome("Keep the original text in the card")
                .localizedCaseInsensitiveContains("original text")
        }
        failed += await check("self-correction keeps the last noun") {
            DictationPolish.apply("send it by thursday no wait friday period")
                == "send it by friday."
        }
        failed += await check("Portuguese digo replaces the discarded word") {
            DictationPolish.apply("marca a reunião terça digo quinta")
                == "marca a reunião quinta"
        }
        failed += await check("digo que is not a correction") {
            DictationPolish.applySelfCorrections("eu digo que sim").localizedCaseInsensitiveContains("digo que")
        }
        failed += await check("spoken punctuation becomes symbols") {
            DictationPolish.apply("ok vírgula vamos ponto final") == "ok, vamos."
        }
        failed += await check("dictionary prompt joins terms") {
            DictionaryHint.whisperPrompt(from: ["Sopro", " WhisperKit "]) == "Sopro, WhisperKit"
        }
        failed += await check("dictionary echo detects recited hint list") {
            DictionaryHint.isEcho(
                "Sopro, WhisperKit, Gustavo",
                prompt: "Sopro, WhisperKit, Gustavo"
            )
        }
        failed += await check("real speech is not a dictionary echo") {
            !DictionaryHint.isEcho(
                "vamos usar o Sopro no Mac",
                prompt: "Sopro, WhisperKit, Gustavo"
            )
        }
        failed += await check("mixed dictation is not sliced every few seconds") {
            TranscriptionPolicy.bilingualMaxChunkSeconds >= 28
                && SpeechSegmenter.chunks(
                    in: sine(seconds: 10, rms: 0.04),
                    maxChunkSeconds: TranscriptionPolicy.bilingualMaxChunkSeconds
                ).count == 1
        }
        failed += await check("a long pause still splits so language can switch") {
            var audio = sine(seconds: 3, rms: 0.04)
            audio += Array(repeating: Float(0), count: 16_000)
            audio += sine(seconds: 3, rms: 0.04)
            return SpeechSegmenter.chunks(
                in: audio,
                maxChunkSeconds: TranscriptionPolicy.bilingualMaxChunkSeconds
            ).count == 2
        }
        failed += await check("only a very long utterance is force-split") {
            SpeechSegmenter.chunks(
                in: sine(seconds: 40, rms: 0.04),
                maxChunkSeconds: TranscriptionPolicy.bilingualMaxChunkSeconds
            ).count >= 2
        }
        failed += await check("force-split windows overlap so a word is not cut in half") {
            let chunks = SpeechSegmenter.chunks(
                in: sine(seconds: 40, rms: 0.04),
                maxChunkSeconds: TranscriptionPolicy.bilingualMaxChunkSeconds
            )
            guard chunks.count >= 2 else { return false }
            return chunks[1].start < chunks[0].end
        }
        failed += await check("does not gut a real product dictation") {
            let raw = "One thing that I want the board to track. I won't track a thread again. I want the board to click in the card. And please, we are creating the link. Currently, it's not working."
            let cleaned = TranscriptCleaner.clean(raw)
            return cleaned.localizedCaseInsensitiveContains("board to track")
                && cleaned.localizedCaseInsensitiveContains("click in the card")
                && cleaned.localizedCaseInsensitiveContains("creating the link")
                && cleaned.localizedCaseInsensitiveContains("not working")
        }
        failed += await check("glues a split brand name") {
            DictionaryCorrector.apply("Charge B is down", dictionary: ["ChargeBee"]) == "ChargeBee is down"
        }
        failed += await check("does not glue a short word onto a dictionary name") {
            DictionaryCorrector.apply("vamos usar o whisperkit", dictionary: ["WhisperKit"])
                == "vamos usar o WhisperKit"
        }
        failed += await check("glues a spoken split of a camelCase name") {
            DictionaryCorrector.apply("abrir o whisper kit", dictionary: ["WhisperKit"])
                == "abrir o WhisperKit"
        }
        failed += await check("does not rewrite unrelated words") {
            DictionaryCorrector.apply("marca a reunião às três", dictionary: ["WhisperKit", "Sopro"])
                == "marca a reunião às três"
        }
        failed += await check("does not eat the next word after a split name") {
            DictionaryCorrector.apply("Charge is down", dictionary: ["ChargeBee"]) == "Charge is down"
        }
        failed += await check("keeps punctuation on a corrected word") {
            DictionaryCorrector.apply("Charge B.", dictionary: ["ChargeBee"]) == "ChargeBee."
        }
        failed += await check("empty dictionary leaves text alone") {
            DictionaryCorrector.apply("Charge B", dictionary: []) == "Charge B"
        }
        failed += await check("learns a close spelling fix") {
            CorrectionLearner.extract(
                original: "send it to Shunade",
                edited: "send it to Sinead",
                dictionary: []
            ) == ["Sinead"]
        }
        failed += await check("learns a one-word spelling fix") {
            CorrectionLearner.extract(
                original: "Shunade",
                edited: "Sinead",
                dictionary: []
            ) == ["Sinead"]
        }
        failed += await check("does not learn a rewrite") {
            CorrectionLearner.extract(
                original: "marca a reunião às três",
                edited: "vou chegar mais tarde hoje",
                dictionary: []
            ).isEmpty
        }
        failed += await check("does not re-add a known spelling") {
            CorrectionLearner.extract(
                original: "send it to Shunade",
                edited: "send it to Sinead",
                dictionary: ["Sinead"]
            ).isEmpty
        }
        failed += await check("merges learned terms into the dictionary list") {
            DictionaryHint.merging(["Sinead", "Sopro"], into: "Sopro, WhisperKit")
                == "Sopro, WhisperKit, Sinead"
        }
        failed += await check("paste mention finds the dictation in a larger field") {
            CorrectionLearner.mentionsPaste(
                original: "send it to Shunade",
                field: "Dear team send it to Shunade thanks"
            )
        }
        failed += await check("caret insert keeps surrounding text") {
            CaretInsert.apply(
                current: "hello world",
                utf16Location: 6,
                utf16Length: 0,
                insertion: "there "
            ) == "hello there world"
        }

        if failed > 0 {
            FileHandle.standardError.write(Data("FAILED \(failed) check(s)\n".utf8))
            exit(1)
        }
        print("OK")
    }

    private static func clipboardStillHoldsDictationAfterSlowPaste() async -> Bool {
        let board = NSPasteboard(name: .init("local.sopro.tests.slow-paste"))
        board.clearContents()
        board.setString("previous", forType: .string)

        await TextInserter.insert(
            "texto ditado",
            onto: board,
            postKeystrokes: false
        )

        try? await Task.sleep(nanoseconds: 400_000_000)
        return board.string(forType: .string) == "texto ditado"
    }

    private static func doesNotRestoreOverNewerCopy() -> Bool {
        let board = NSPasteboard(name: .init("local.sopro.tests.user-copy"))
        board.clearContents()
        board.setString("previous", forType: .string)
        let snapshot = PasteboardSnapshot.capture(board)

        board.clearContents()
        board.setString("texto ditado", forType: .string)
        let written = board.changeCount

        board.clearContents()
        board.setString("o usuario copiou outra coisa", forType: .string)

        return snapshot?.shouldRestore(to: board, writtenChangeCount: written) == false
    }
}

@discardableResult
private func check(_ name: String, _ body: () async -> Bool) async -> Int {
    let passed = await body()
    print(passed ? "PASS  \(name)" : "FAIL  \(name)")
    return passed ? 0 : 1
}

private func sine(seconds: Double, rms: Float, sampleRate: Double = 16_000) -> [Float] {
    let count = Int(sampleRate * seconds)
    let amplitude = rms * sqrt(2)
    let step = Float(2 * Double.pi * 180 / sampleRate)
    var phase: Float = 0
    return (0..<count).map { _ in
        defer { phase += step }
        return amplitude * sin(phase)
    }
}

private func noise(seconds: Double, rms: Float) -> [Float] {
    var generator = SystemRandomNumberGenerator()
    let count = Int(seconds * 16_000)
    // Uniform in [-a, a] has RMS a/√3.
    let amplitude = rms * Float(3).squareRoot()
    return (0..<count).map { _ in Float.random(in: -amplitude...amplitude, using: &generator) }
}

private func readWav(_ path: String) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buffer)) != nil,
          let channel = buffer.floatChannelData?[0]
    else { return nil }
    return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
}
