import CoreML
import Foundation
import WhisperKit

/// One speech-to-text backend. `AppModel` talks only to this; the menu picks which one.
protocol SpeechEngine: AnyObject, Sendable {
    var onPreview: (@Sendable (String) -> Void)? { get set }

    func load(
        model: WhisperModelOption,
        languages: Set<SpokenLanguage>,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws

    func startPreview(languages: Set<SpokenLanguage>) async
    func considerPreview(_ samples: [Float]) async
    func cancelPreview() async

    func transcribe(
        samples: [Float],
        languages: Set<SpokenLanguage>,
        dictionary: [String]
    ) async throws -> (text: String, language: String?)
}

final class WhisperService: SpeechEngine, @unchecked Sendable {
    private var kit: WhisperKit?
    private var ahead: DecodeAhead?
    private let downloadBase: URL

    var onPreview: (@Sendable (String) -> Void)?

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        downloadBase = support.appendingPathComponent("Sopro/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloadBase, withIntermediateDirectories: true)
    }

    func load(
        model: WhisperModelOption,
        languages: Set<SpokenLanguage>,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        _ = languages
        await ahead?.invalidate()
        await ahead?.drain()
        kit = nil
        ahead = nil
        onProgress(0.02, "Baixando o reconhecimento de voz (\(model.title))…")

        let folder = try await WhisperKit.download(
            variant: model.rawValue,
            downloadBase: downloadBase,
            progressCallback: { progress in
                onProgress(max(0.02, progress.fractionCompleted * 0.72), "Baixando o reconhecimento de voz (\(model.title))…")
            }
        )

        onProgress(0.78, "Preparando o reconhecimento de voz…")

        let compute = ModelComputeOptions(
            melCompute: .cpuOnly,
            audioEncoderCompute: .cpuAndNeuralEngine,
            textDecoderCompute: .cpuAndNeuralEngine
        )

        do {
            kit = try await makeKit(folder: folder, compute: compute)
        } catch {
            let cpu = ModelComputeOptions(
                melCompute: .cpuOnly,
                audioEncoderCompute: .cpuOnly,
                textDecoderCompute: .cpuOnly
            )
            kit = try await makeKit(folder: folder, compute: cpu)
        }

        onProgress(1, "Pronto")
    }

    func startPreview(languages: Set<SpokenLanguage>) async {
        await ahead?.invalidate()
        await ahead?.drain()
        guard let kit else { return }
        ahead = DecodeAhead(kit: kit, languages: languages) { [weak self] text in
            self?.onPreview?(text)
        }
    }

    func considerPreview(_ samples: [Float]) async {
        await ahead?.consider(samples)
    }

    func cancelPreview() async {
        await ahead?.invalidate()
        await ahead?.drain()
    }

    func transcribe(
        samples: [Float],
        languages: Set<SpokenLanguage>,
        dictionary: [String] = []
    ) async throws -> (text: String, language: String?) {
        guard let kit else {
            throw WhisperServiceError.notReady
        }
        guard SpeechGate.hasVoice(samples) else {
            await cancelPreview()
            return ("", nil)
        }

        let allowed = SpokenLanguage.allCases.filter { languages.contains($0) }
        guard !allowed.isEmpty else {
            await cancelPreview()
            return ("", nil)
        }

        let speech = TranscriptionInput.slice(from: samples)
        guard !speech.isEmpty else {
            await cancelPreview()
            return ("", nil)
        }

        let dictionaryPrompt = DictionaryHint.whisperPrompt(from: dictionary)
        let promptTokens = whisperPromptTokens(dictionaryPrompt, kit: kit)
        let mixed = allowed.count > 1
        let harvested = await ahead?.harvest(
            finalVoicedCount: speech.count,
            mixedLanguages: mixed
        )
        await ahead?.invalidate()
        // Accuracy over speed: the final pass always reads the whole recording.
        // The preview was decoded from an older, shorter buffer and can miss the last word.
        _ = harvested

        if !mixed {
            let code = allowed[0].whisperCode
            let text = try await decodeAvoidingDictionaryEcho(
                samples: speech,
                language: code,
                kit: kit,
                promptTokens: promptTokens,
                dictionaryPrompt: dictionaryPrompt
            )
            return (TranscriptCleaner.clean(text), code)
        }

        let chunks = SpeechSegmenter.covering(
            SpeechSegmenter.chunks(
                in: speech,
                maxChunkSeconds: TranscriptionPolicy.bilingualMaxChunkSeconds
            ),
            total: speech.count
        )

        var parts: [String] = []
        var used: [String] = []
        var previous: String? = await whisperResolveLanguage(
            speech,
            allowed: allowed,
            previous: nil,
            kit: kit
        )

        for chunk in chunks {
            let slice = Array(speech[chunk.start..<chunk.end])
            let duration = Double(slice.count) / AudioCapture.sampleRate
            let code: String
            if duration < 0.85, let previous {
                code = previous
            } else {
                code = await whisperResolveLanguage(slice, allowed: allowed, previous: previous, kit: kit)
            }
            let raw = try await decodeAvoidingDictionaryEcho(
                samples: slice,
                language: code,
                kit: kit,
                promptTokens: promptTokens,
                dictionaryPrompt: dictionaryPrompt
            )
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(trimmed)
                if used.last != code {
                    used.append(code)
                }
                previous = code
            }
        }

        return (TranscriptCleaner.clean(parts.joined(separator: " ")), used.isEmpty ? nil : used.joined(separator: "+"))
    }

    private func makeKit(folder: URL, compute: ModelComputeOptions) async throws -> WhisperKit {
        let config = WhisperKitConfig(
            modelFolder: folder.path,
            computeOptions: compute,
            verbose: false,
            logLevel: .error,
            prewarm: true,
            load: true,
            download: false
        )
        return try await WhisperKit(config)
    }
}

/// Re-decodes the growing capture buffer for UI preview only.
/// Key-up reuses a fresh preview; otherwise it runs `transcribe`.
actor DecodeAhead {
    struct Harvest: Sendable {
        let text: String
        let voicedCount: Int
        let language: String?
    }

    private let kit: WhisperKit
    private let allowed: [SpokenLanguage]
    private let onPreview: @Sendable (String) -> Void
    private let generation = DecodeAheadGeneration()
    private var lastDecodedCount = 0
    private var latest: Harvest?
    private var busy = false

    init(
        kit: WhisperKit,
        languages: Set<SpokenLanguage>,
        onPreview: @escaping @Sendable (String) -> Void
    ) {
        self.kit = kit
        self.allowed = SpokenLanguage.allCases.filter { languages.contains($0) }
        self.onPreview = onPreview
    }

    func consider(_ samples: [Float]) {
        let speech = TranscriptionInput.slice(from: samples)
        guard !busy, DecodeAheadPolicy.shouldDecode(
            lastDecodedCount: lastDecodedCount,
            total: speech.count
        ) else { return }
        busy = true
        lastDecodedCount = speech.count
        let gen = generation.current
        let copy = speech
        Task {
            let text = await self.decodeGrowingBuffer(copy, generation: gen)
            self.finishJob(text: text, voicedCount: copy.count, generation: gen)
        }
    }

    func invalidate() {
        generation.bump()
        lastDecodedCount = 0
    }

    func drain() async {
        while busy {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func harvest(finalVoicedCount: Int, mixedLanguages: Bool) async -> Harvest? {
        _ = mixedLanguages
        if busy, !DecodeAheadPolicy.shouldReuseFinal(
            decodedCount: lastDecodedCount,
            total: finalVoicedCount,
            hasText: true
        ) {
            generation.bump()
        }
        await drain()
        return latest
    }

    private func finishJob(text: String, voicedCount: Int, generation: Int) {
        busy = false
        guard generation == self.generation.current, !text.isEmpty else { return }
        let bilingual = allowed.count > 1
        latest = Harvest(
            text: text,
            voicedCount: voicedCount,
            language: bilingual ? "mixed" : allowed.first?.whisperCode
        )
        onPreview(text)
    }

    private func decodeGrowingBuffer(_ samples: [Float], generation: Int) async -> String {
        guard !samples.isEmpty, !allowed.isEmpty else { return "" }

        let bilingual = allowed.count > 1
        let language = whisperPreferredCode(allowed)
        let token = self.generation
        let callback = whisperStopCallback(generation: token, expected: generation)

        let raw = (try? await whisperDecode(
            samples: samples,
            language: language,
            kit: kit,
            detectLanguage: bilingual && language == nil,
            fallbacks: TranscriptionPolicy.previewFallbackCount,
            callback: callback
        )) ?? ""
        return TranscriptCleaner.clean(raw)
    }
}

final class DecodeAheadGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

fileprivate func whisperPreferredCode(_ allowed: [SpokenLanguage]) -> String? {
    allowed.count == 1 ? allowed[0].whisperCode : nil
}

fileprivate func whisperPromptTokens(_ prompt: String, kit: WhisperKit) -> [Int]? {
    guard !prompt.isEmpty, let tokenizer = kit.tokenizer else { return nil }
    let ids = tokenizer.encode(text: prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
    return ids.isEmpty ? nil : ids
}

fileprivate func decodeAvoidingDictionaryEcho(
    samples: [Float],
    language: String?,
    kit: WhisperKit,
    promptTokens: [Int]?,
    dictionaryPrompt: String,
    detectLanguage: Bool = false
) async throws -> String {
    let text = try await whisperDecode(
        samples: samples,
        language: language,
        kit: kit,
        detectLanguage: detectLanguage,
        promptTokens: promptTokens
    )
    guard promptTokens != nil, DictionaryHint.isEcho(text, prompt: dictionaryPrompt) else {
        return text
    }
    return try await whisperDecode(
        samples: samples,
        language: language,
        kit: kit,
        detectLanguage: detectLanguage
    )
}

fileprivate func whisperDecode(
    samples: [Float],
    language: String?,
    kit: WhisperKit,
    detectLanguage: Bool = false,
    fallbacks: Int = TranscriptionPolicy.temperatureFallbackCount,
    promptTokens: [Int]? = nil,
    callback: TranscriptionCallback? = nil
) async throws -> String {
    let options = DecodingOptions(
        task: .transcribe,
        language: language,
        temperature: 0,
        temperatureFallbackCount: fallbacks,
        usePrefillPrompt: language != nil,
        detectLanguage: detectLanguage,
        skipSpecialTokens: true,
        withoutTimestamps: true,
        windowClipTime: TranscriptionPolicy.windowClipTime,
        promptTokens: promptTokens,
        suppressBlank: true,
        compressionRatioThreshold: TranscriptionPolicy.compressionRatioThreshold,
        logProbThreshold: TranscriptionPolicy.logProbThreshold,
        firstTokenLogProbThreshold: TranscriptionPolicy.firstTokenLogProbThreshold,
        noSpeechThreshold: TranscriptionPolicy.noSpeechThreshold,
        concurrentWorkerCount: 1
    )
    let results = try await kit.transcribe(
        audioArray: samples,
        decodeOptions: options,
        callback: callback ?? whisperStopCallback(generation: nil, expected: 0)
    )
    return whisperJoinSegments(results.flatMap(\.segments))
}

fileprivate func whisperStopCallback(
    generation: DecodeAheadGeneration?,
    expected: Int
) -> TranscriptionCallback {
    { progress in
        if let generation, generation.current != expected {
            return false
        }
        // Only the preview stops on compression: a long final dictation can look
        // "compressible" and stopping it there drops the end of what was said.
        if generation != nil, let ratio = progress.compressionRatio,
           ratio > TranscriptionPolicy.compressionRatioThreshold {
            return false
        }
        if TranscriptCleaner.isRunawayRepetition(progress.text) {
            return false
        }
        return nil
    }
}

fileprivate func whisperJoinSegments(_ segments: [TranscriptionSegment]) -> String {
    var parts: [String] = []
    var last = ""
    for segment in segments {
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TranscriptCleaner.shouldKeepSegment(
            text: text,
            avgLogprob: segment.avgLogprob,
            compressionRatio: segment.compressionRatio
        ) else {
            DecodeTrace.shared.noteDropped(text, avgLogprob: segment.avgLogprob)
            continue
        }
        let normalized = text.lowercased()
        guard normalized != last else { continue }
        parts.append(text)
        last = normalized
    }
    return parts.joined(separator: " ")
}

fileprivate func whisperResolveLanguage(
    _ samples: [Float],
    allowed: [SpokenLanguage],
    previous: String?,
    kit: WhisperKit
) async -> String {
    guard let detected = try? await kit.detectLangauge(audioArray: samples) else {
        return previous ?? allowed[0].whisperCode
    }

    var scores: [String: Float] = [:]
    for language in allowed {
        var best = detected.langProbs[language.whisperCode] ?? -100
        for alias in language.aliases where alias != language.whisperCode {
            best = max(best, (detected.langProbs[alias] ?? -100) - 0.12)
        }
        scores[language.whisperCode] = best
    }

    let ranked = scores.sorted { $0.value > $1.value }
    guard let top = ranked.first else {
        return previous ?? allowed[0].whisperCode
    }
    if let previous, let hold = scores[previous], top.key != previous,
       top.value < hold + TranscriptionPolicy.languageHoldMargin {
        return previous
    }
    return top.key
}

enum WhisperServiceError: LocalizedError {
    case notReady

    var errorDescription: String? {
        "O reconhecimento de voz ainda está preparando."
    }
}
