import AVFoundation
import Foundation
import Speech

/// Apple's on-device dictation (`SpeechAnalyzer` + `DictationTranscriber`, macOS 26+).
///
/// This is the same engine as system Dictation: punctuation and conversational
/// spelling, not the long-form `SpeechTranscriber` model. Audio is streamed
/// while the user holds fn; paste waits for the session to finalize so volatile
/// guesses like "triing" are not inserted.
@available(macOS 26.0, *)
final class AppleSpeechService: SpeechEngine, @unchecked Sendable {
    var onPreview: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private var session: AppleSpeechSession?

    static var isSupported: Bool { true }

    func load(
        model: WhisperModelOption,
        languages: Set<SpokenLanguage>,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        _ = model
        await dropSession()
        guard Self.isSupported else { throw AppleSpeechError.unsupportedSystem }

        onProgress(0.05, "Verificando o Ditado do Mac…")
        let wanted = SpokenLanguage.allCases.filter { languages.contains($0) }
        let locales = wanted.isEmpty ? [SpokenLanguage.portuguese] : wanted
        let step = 0.9 / Double(locales.count)
        for (index, language) in locales.enumerated() {
            let base = 0.05 + step * Double(index)
            let locale = try await Self.resolveLocale(for: language)
            try await Self.ensureAssets(for: locale) { fraction in
                onProgress(base + fraction * step, "Baixando o Ditado do Mac em \(language.menuTitle)…")
            }
        }
        onProgress(0.97, "Preparando o Ditado do Mac…")
        let locale = try await Self.resolveLocale(for: Self.primary(languages))
        let warm = try await AppleSpeechSession.make(locale: locale, dictionary: []) { _ in }
        await warm.cancel()
        onProgress(1, "Pronto")
    }

    func startPreview(languages: Set<SpokenLanguage>) async {
        await dropSession()
        let dictionary = await MainActor.run { SettingsStore.shared.customDictionary }
        guard let locale = try? await Self.resolveLocale(for: Self.primary(languages)),
              let next = try? await AppleSpeechSession.make(
                  locale: locale,
                  dictionary: dictionary,
                  onUpdate: { [weak self] text in
                      self?.onPreview?(text)
                  }
              )
        else { return }
        setSession(next)
    }

    func considerPreview(_ samples: [Float]) async {
        await currentSession()?.feed(samples)
    }

    func cancelPreview() async {
        await dropSession()
    }

    func transcribe(
        samples: [Float],
        languages: Set<SpokenLanguage>,
        dictionary: [String]
    ) async throws -> (text: String, language: String?) {
        guard Self.isSupported else { throw AppleSpeechError.unsupportedSystem }

        let language = Self.primary(languages)
        let live = takeSession()
        if live == nil, !SpeechGate.hasVoice(samples) {
            return ("", nil)
        }

        let session: AppleSpeechSession
        if let live {
            session = live
        } else {
            let locale = try await Self.resolveLocale(for: language)
            session = try await AppleSpeechSession.make(locale: locale, dictionary: dictionary) { _ in }
        }
        await session.feed(samples)
        let text = await session.finish()
        return (text, language.whisperCode)
    }

    // MARK: - Session bookkeeping

    private func setSession(_ value: AppleSpeechSession?) {
        lock.lock()
        session = value
        lock.unlock()
    }

    private func currentSession() -> AppleSpeechSession? {
        lock.lock()
        defer { lock.unlock() }
        return session
    }

    private func takeSession() -> AppleSpeechSession? {
        lock.lock()
        defer { lock.unlock() }
        let value = session
        session = nil
        return value
    }

    private func dropSession() async {
        await takeSession()?.cancel()
    }

    // MARK: - Locale and assets

    /// Apple runs one locale per session. Portuguese wins when both are on.
    static func primary(_ languages: Set<SpokenLanguage>) -> SpokenLanguage {
        SpokenLanguage.allCases.first { languages.contains($0) } ?? .portuguese
    }

    static func resolveLocale(for language: SpokenLanguage) async throws -> Locale {
        let wanted = Locale(identifier: language.appleLocaleIdentifier)
        if let match = await DictationTranscriber.supportedLocale(equivalentTo: wanted) {
            return match
        }
        throw AppleSpeechError.localeUnsupported(language.menuTitle)
    }

    static func ensureAssets(
        for locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let probe = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        let status = await AssetInventory.status(forModules: [probe])
        switch status {
        case .unsupported:
            throw AppleSpeechError.localeUnsupported(locale.identifier)
        case .installed:
            onProgress(1)
            return
        case .supported, .downloading:
            break
        @unknown default:
            break
        }

        _ = try? await AssetInventory.reserve(locale: locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) else {
            onProgress(1)
            return
        }
        let progress = request.progress
        let poll = Task {
            while !Task.isCancelled {
                onProgress(min(0.99, progress.fractionCompleted))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { poll.cancel() }
        try await request.downloadAndInstall()
        onProgress(1)
    }
}

/// One `SpeechAnalyzer` run: audio in, volatile text out, finalized text at the end.
@available(macOS 26.0, *)
actor AppleSpeechSession {
    private let transcriber: DictationTranscriber
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    private let converter: AVAudioConverter?
    private let onUpdate: @Sendable (String) -> Void

    private var fed = 0
    private var finalized: [String] = []
    private var volatile = ""
    private var results: Task<Void, Never>?
    private var closed = false

    static func make(
        locale: Locale,
        dictionary: [String],
        onUpdate: @escaping @Sendable (String) -> Void
    ) async throws -> AppleSpeechSession {
        let preset = DictationTranscriber.Preset.progressiveLongDictation
        let transcriber = DictationTranscriber(
            locale: locale,
            contentHints: preset.contentHints,
            transcriptionOptions: preset.transcriptionOptions.union([.punctuation]),
            reportingOptions: preset.reportingOptions.union([.volatileResults]),
            attributeOptions: preset.attributeOptions
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let source = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioCapture.sampleRate,
            channels: 1,
            interleaved: false
        ) else { throw AppleSpeechError.audioFormat }
        let target = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: source
        ) ?? source

        if !dictionary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings = [.general: dictionary]
            try await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: target)

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let session = AppleSpeechSession(
            transcriber: transcriber,
            analyzer: analyzer,
            continuation: continuation,
            source: source,
            target: target,
            onUpdate: onUpdate
        )
        try await analyzer.start(inputSequence: stream)
        await session.listen()
        return session
    }

    private init(
        transcriber: DictationTranscriber,
        analyzer: SpeechAnalyzer,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        source: AVAudioFormat,
        target: AVAudioFormat,
        onUpdate: @escaping @Sendable (String) -> Void
    ) {
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.continuation = continuation
        self.source = source
        self.target = target
        self.onUpdate = onUpdate
        let same = abs(source.sampleRate - target.sampleRate) < 1
            && source.channelCount == target.channelCount
            && source.commonFormat == target.commonFormat
        converter = same ? nil : AVAudioConverter(from: source, to: target)
    }

    private func listen() {
        results = Task { [weak self] in
            guard let self else { return }
            do {
                for try await result in self.transcriber.results {
                    await self.absorb(result)
                }
            } catch {
                // Cancelled or finished; whatever was collected stands.
            }
        }
    }

    private func absorb(_ result: DictationTranscriber.Result) {
        let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isFinal {
            volatile = ""
            if !text.isEmpty { finalized.append(text) }
        } else {
            volatile = text
        }
        let joined = current
        if !joined.isEmpty { onUpdate(joined) }
    }

    private var current: String {
        (finalized + [volatile]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// `samples` is the whole capture so far; only the unseen tail is sent.
    func feed(_ samples: [Float]) {
        guard !closed, samples.count > fed else { return }
        let tail = Array(samples[fed...])
        fed = samples.count
        guard let buffer = makeBuffer(tail) else { return }
        continuation.yield(AnalyzerInput(buffer: buffer))
    }

    func finish() async -> String {
        guard !closed else { return current }
        closed = true
        continuation.finish()
        let analyzer = self.analyzer
        let results = self.results
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                await results?.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
            await group.next()
            group.cancelAll()
        }
        return current
    }

    func cancel() async {
        guard !closed else { return }
        closed = true
        continuation.finish()
        results?.cancel()
        await analyzer.cancelAndFinishNow()
    }

    private func makeBuffer(_ chunk: [Float]) -> AVAudioPCMBuffer? {
        guard !chunk.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(chunk.count)),
              let channel = input.floatChannelData?[0]
        else { return nil }
        input.frameLength = AVAudioFrameCount(chunk.count)
        chunk.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            channel.update(from: base, count: chunk.count)
        }
        guard let converter else { return input }

        let ratio = target.sampleRate / source.sampleRate
        let frames = AVAudioFrameCount(Double(chunk.count) * ratio) + 2
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames) else { return nil }
        output.frameLength = output.frameCapacity
        var error: NSError?
        var consumed = false
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        return error == nil ? output : nil
    }
}

enum AppleSpeechError: LocalizedError {
    case unsupportedSystem
    case localeUnsupported(String)
    case audioFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedSystem:
            return TranscriptionEngine.appleUnavailableHelp
        case .localeUnsupported(let name):
            return "O Ditado do Mac não tem \(name) neste computador."
        case .audioFormat:
            return "Não deu para preparar o áudio para o Ditado do Mac."
        }
    }
}
