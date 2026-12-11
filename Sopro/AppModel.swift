import Foundation
import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Phase: Equatable {
        case starting
        case downloading
        case loading
        case ready
        case listening
        case transcribing
        case needsPermissions
        case failed
    }

    var phase: Phase = .starting {
        didSet { hotkey.escapeArmed = phase == .listening || phase == .transcribing }
    }
    var enabledLanguages: Set<SpokenLanguage> = SettingsStore.shared.enabledLanguages
    var modelChoice: WhisperModelOption = SettingsStore.shared.model
    var engineChoice: TranscriptionEngine = SettingsStore.shared.engine
    var detectedLanguage: String?
    var waveform: [Float] = Array(repeating: 0, count: 48)
    var downloadProgress: Double = 0
    var statusLine = "A carregar…"
    var lastTranscript = "" {
        didSet { hotkey.pasteLastArmed = !lastTranscript.isEmpty }
    }
    var livePreview = ""
    var errorMessage: String?
    var micGranted = Permissions.microphoneGranted
    var axGranted = Permissions.accessibilityGranted
    var isHandsFree = false
    var isPlacementMode = false
    var pillWasPlaced = SettingsStore.shared.hasCustomPillPosition
    var onboardingStep: OnboardingStep = SettingsStore.shared.onboardingStep {
        didSet { SettingsStore.shared.onboardingStep = onboardingStep }
    }
    var isOnboardingVisible = false
    var keyboardAcknowledged = SettingsStore.shared.keyboardStepAcknowledged
    var hotkeyEnabled = false
    var runningAppPath = Bundle.main.bundlePath
    var aiCleanupEnabled = SettingsStore.shared.aiCleanupEnabled {
        didSet { SettingsStore.shared.aiCleanupEnabled = aiCleanupEnabled }
    }
    var dictionaryText = SettingsStore.shared.dictionaryText {
        didSet { SettingsStore.shared.dictionaryText = dictionaryText }
    }
    var snippetsText = SettingsStore.shared.snippetsText {
        didSet { SettingsStore.shared.snippetsText = snippetsText }
    }
    var learnedTerms = SettingsStore.shared.learnedTerms {
        didSet { SettingsStore.shared.learnedTerms = learnedTerms }
    }
    var recentHistory: [DictationHistory.Entry] = []
    var isCommandMode = false
    var silenceWarning = false
    /// Short message for the pill after a dictation (cancelled, clipboard, command errors).
    var pillNotice: String?

    var menuIcon: String {
        if isHandsFree { return "mic.fill" }
        switch phase {
        case .listening: return "mic.fill"
        case .transcribing: return "ellipsis.circle"
        case .failed, .needsPermissions: return "exclamationmark.circle"
        default: return "waveform"
        }
    }

    var pillCaption: String {
        if isPlacementMode { return "Arraste para o lugar" }
        if phase == .listening {
            if silenceWarning { return "Não ouço nada…" }
            if isCommandMode, livePreview.isEmpty { return "Comando — diga o que fazer" }
            if !livePreview.isEmpty { return truncatedCaption(livePreview) }
            if isHandsFree { return "Livre  fn fn" }
            return "Segure  fn"
        }
        if isHandsFree { return "Livre  fn fn" }
        if phase == .transcribing { return "" }
        if let pillNotice { return pillNotice }
        if statusLine == "Nada ouvido" { return statusLine }
        if !lastTranscript.isEmpty, statusLine == lastTranscript {
            return truncatedCaption(lastTranscript)
        }
        return "\(SpokenLanguage.label(for: enabledLanguages))  ·  fn"
    }

    var pillCaptionIsPreview: Bool {
        phase == .listening && !livePreview.isEmpty
    }

    private func truncatedCaption(_ text: String) -> String {
        if text.count > 42 {
            return String(text.prefix(41)) + "…"
        }
        return text
    }

    private var whisper: any SpeechEngine = WhisperService()
    private let capture = AudioCapture()
    private let hotkey = FnHotkeyMonitor()
    private var pill: PillWindowController?
    private var onboarding: OnboardingWindowController?
    private var hideWorkItem: DispatchWorkItem?
    private var doubleTapWork: DispatchWorkItem?
    private var engineReady = false
    private var pressStartedAt: Date?
    private var lastQuickReleaseAt: Date?
    private var ignoreNextFnRelease = false
    private var permissionTimer: Timer?
    private var insertionTarget: NSRunningApplication?
    private var insertionAnchor: FocusedField.Anchor?
    private var previewPump: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?
    private var transcribeGeneration = 0
    private let editMonitor = EditMonitor()
    private var listeningStartedAt: Date?
    private var lastVoiceAt: Date?
    private var silenceTimer: Timer?
    /// Window title and text before the caret, captured when recording starts, for spelling hints.
    private var insertionContext: String?
    private let silenceWarnAfter: TimeInterval = 5
    private let handsFreeSilenceStop: TimeInterval = 15
    private let maxRecording: TimeInterval = 20 * 60
    private let tailGrace: TimeInterval = 0.4
    private let holdThreshold: TimeInterval = 0.28
    private let doubleTapWindow: TimeInterval = 0.55

    func start() async {
        pill = PillWindowController(model: self)
        onboarding = OnboardingWindowController(model: self)
        refreshPermissions()
        SettingsStore.shared.enabledLanguages = enabledLanguages

        hotkey.onPress = { [weak self] in
            self?.fnPressed()
        }
        hotkey.onRelease = { [weak self] in
            self?.fnReleased()
        }
        hotkey.onInterrupted = { [weak self] in
            self?.stopListening(transcribe: false, keepVisible: false)
        }
        hotkey.onCommandPress = { [weak self] in
            self?.commandPressed()
        }
        hotkey.onEscape = { [weak self] in
            self?.cancelDictation()
        }
        hotkey.onPasteLast = { [weak self] in
            self?.pasteLastTranscript()
        }
        hotkey.start()

        if engineChoice == .apple, !TranscriptionEngine.appleAvailable {
            engineChoice = .whisper
            SettingsStore.shared.engine = .whisper
        }
        whisper = makeEngine(for: engineChoice)
        wirePreview()

        capture.onLevel = { [weak self] level, samples in
            self?.waveform = samples
            // Same 0.006 RMS the speech gate starts from (level = rms × 8).
            if level >= 0.048 {
                self?.lastVoiceAt = Date()
            }
        }
        recentHistory = DictationHistory.shared.recent()

        if SettingsStore.shared.hasCompletedOnboarding {
            hotkeyEnabled = true
            await ensureReady()
        } else {
            if SettingsStore.shared.onboardingStep == .welcome {
                if Permissions.microphoneGranted {
                    onboardingStep = .accessibility
                }
            }
            presentOnboarding()
        }

        startPermissionPolling()
    }

    func presentOnboarding() {
        if SettingsStore.shared.hasCompletedOnboarding {
            onboardingStep = .welcome
        }
        isOnboardingVisible = true
        onboarding?.show()
        refreshPermissions()
    }

    func finishOnboarding() {
        SettingsStore.shared.hasCompletedOnboarding = true
        isOnboardingVisible = false
        isPlacementMode = false
        hotkeyEnabled = true
        onboarding?.close()
        pill?.hide(silent: true)
        Task { await ensureReady() }
    }

    func skipOnboardingToEnd() {
        finishOnboarding()
    }

    func goForward() {
        guard let next = OnboardingStep(rawValue: onboardingStep.rawValue + 1) else {
            finishOnboarding()
            return
        }
        if next == .placePill {
            beginPillPlacement()
        }
        if next == .model {
            isPlacementMode = false
        }
        onboardingStep = next
        if next == .model {
            Task { await ensureReady() }
        }
    }

    func goBack() {
        guard let previous = OnboardingStep(rawValue: onboardingStep.rawValue - 1) else { return }
        if onboardingStep == .placePill {
            isPlacementMode = false
            pill?.hide(silent: true)
        }
        onboardingStep = previous
        if previous == .placePill {
            beginPillPlacement()
        }
    }

    func beginPillPlacement() {
        isPlacementMode = true
        hideWorkItem?.cancel()
        pill?.show()
    }

    func revealPill() {
        hideWorkItem?.cancel()
        pill?.show()
        if !isPlacementMode {
            scheduleHide(after: 4)
        }
    }

    func acknowledgeKeyboard() {
        keyboardAcknowledged = true
        SettingsStore.shared.keyboardStepAcknowledged = true
    }

    func refreshPermissions() {
        micGranted = Permissions.microphoneGranted
        axGranted = Permissions.accessibilityGranted
        if axGranted {
            hotkey.ensureTap()
        }
        if !micGranted || !axGranted {
            if phase != .listening, phase != .transcribing, SettingsStore.shared.hasCompletedOnboarding {
                phase = .needsPermissions
                statusLine = "Falta permissão de microfone ou Acessibilidade."
            }
        }
    }

    func requestMicrophone() {
        Task {
            _ = await Permissions.requestMicrophone()
            refreshPermissions()
        }
    }

    func requestAccessibility() {
        Permissions.openAccessibilitySettings()
        refreshPermissions()
    }

    func relaunchToApplyAccessibility() {
        SettingsStore.shared.onboardingStep = onboardingStep
        Permissions.relaunch()
    }

    func cycleLanguage() {
        let presets: [Set<SpokenLanguage>] = [
            [.portuguese, .english],
            [.portuguese],
            [.english]
        ]
        let current = enabledLanguages
        let index = presets.firstIndex(of: current).map { presets.index(after: $0) } ?? 0
        let next = index == presets.endIndex ? presets[0] : presets[index]
        setEnabledLanguages(next)
    }

    func setLanguage(_ value: SpokenLanguage, enabled: Bool) {
        var next = enabledLanguages
        if enabled {
            next.insert(value)
        } else if next.count > 1 {
            next.remove(value)
        }
        setEnabledLanguages(next)
    }

    func setEnabledLanguages(_ value: Set<SpokenLanguage>) {
        let next = value.isEmpty ? Set<SpokenLanguage>([.portuguese]) : value
        let changed = next != enabledLanguages
        enabledLanguages = next
        SettingsStore.shared.enabledLanguages = next
        // Apple's assets are per locale; make sure the newly enabled one is installed.
        if changed, engineChoice == .apple, engineReady, phase != .listening {
            Task { await ensureReady(force: true) }
        }
    }

    func changeModel(_ option: WhisperModelOption) {
        modelChoice = option
        SettingsStore.shared.model = option
        Task { await ensureReady(force: true) }
    }

    func changeEngine(_ option: TranscriptionEngine) {
        guard option != engineChoice else { return }
        if option == .apple, !TranscriptionEngine.appleAvailable { return }
        if phase == .listening || isHandsFree {
            stopListening(transcribe: false, keepVisible: false)
        }
        engineChoice = option
        SettingsStore.shared.engine = option
        let previous = whisper
        whisper = makeEngine(for: option)
        wirePreview()
        Task { await previous.cancelPreview() }
        Task { await ensureReady(force: true) }
    }

    private func makeEngine(for option: TranscriptionEngine) -> any SpeechEngine {
        if option == .apple, #available(macOS 26.0, *), AppleSpeechService.isSupported {
            return AppleSpeechService()
        }
        return WhisperService()
    }

    private func wirePreview() {
        whisper.onPreview = { [weak self] text in
            Task { @MainActor in
                guard let self, self.phase == .listening else { return }
                self.livePreview = text
            }
        }
    }

    func toggleFromPill() {
        guard hotkeyEnabled || isOnboardingVisible else { return }
        if isHandsFree || phase == .listening {
            stopListening(transcribe: true, keepVisible: false)
        } else if engineReady {
            startListening(handsFree: true)
        }
    }

    func cancelFromPill() {
        guard hotkeyEnabled || isOnboardingVisible else { return }
        stopListening(transcribe: false, keepVisible: false)
    }

    func resizePill(to size: CGSize) {
        pill?.resize(to: size)
    }

    private func startPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }
    }

    private func fnPressed() {
        guard hotkeyEnabled, !isPlacementMode else { return }
        hideWorkItem?.cancel()
        doubleTapWork?.cancel()
        refreshPermissions()

        let now = Date()
        pressStartedAt = now

        if isHandsFree {
            return
        }

        if let last = lastQuickReleaseAt, now.timeIntervalSince(last) < doubleTapWindow {
            lastQuickReleaseAt = nil
            ignoreNextFnRelease = true
            startListening(handsFree: true)
            return
        }

        if phase != .listening { isCommandMode = false }
        startListening(handsFree: false)
    }

    /// fn + Control, held: the speech is an instruction for the selected text.
    private func commandPressed() {
        guard hotkeyEnabled, !isPlacementMode, !isHandsFree, phase != .listening else { return }
        hideWorkItem?.cancel()
        doubleTapWork?.cancel()
        lastQuickReleaseAt = nil
        refreshPermissions()
        pressStartedAt = Date()
        isCommandMode = true
        startListening(handsFree: false)
        if phase != .listening { isCommandMode = false }
    }

    private func fnReleased() {
        guard hotkeyEnabled, !isPlacementMode else { return }

        if ignoreNextFnRelease {
            ignoreNextFnRelease = false
            pressStartedAt = nil
            return
        }

        let pressedFor = pressStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        pressStartedAt = nil

        if isHandsFree {
            stopListening(transcribe: true, keepVisible: false)
            return
        }

        guard phase == .listening else {
            scheduleHide()
            return
        }

        if pressedFor < holdThreshold {
            lastQuickReleaseAt = Date()
            let work = DispatchWorkItem { [weak self] in
                self?.cancelQuickTap()
            }
            doubleTapWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
            return
        }

        lastQuickReleaseAt = nil
        stopListening(transcribe: true, keepVisible: false)
    }

    private func cancelQuickTap() {
        lastQuickReleaseAt = nil
        guard !isHandsFree, phase == .listening else { return }
        stopPreview()
        livePreview = ""
        _ = capture.stop()
        Task { await whisper.cancelPreview() }
        phase = engineReady ? .ready : phase
        waveform = Array(repeating: 0, count: 48)
        statusLine = "Segure fn, ou toque duas vezes"
        scheduleHide()
    }

    private func startListening(handsFree: Bool) {
        if phase != .listening {
            rememberInsertionPoint()
            pillNotice = nil
        }
        pill?.show()

        guard micGranted else {
            statusLine = "Permita o microfone."
            phase = .needsPermissions
            return
        }
        guard axGranted else {
            statusLine = "Ative Acessibilidade para o fn."
            phase = .needsPermissions
            return
        }
        guard engineReady else {
            statusLine = "Quase pronto, aguarde…"
            return
        }
        if phase == .transcribing {
            transcribeGeneration += 1
            transcribeTask?.cancel()
            transcribeTask = nil
            phase = .ready
        }
        if phase == .listening {
            let pinning = handsFree && !isHandsFree
            isHandsFree = handsFree
            if pinning { PillSound.play(.pinned) }
            statusLine = handsFree ? "Livre — toque fn para encerrar" : "Ouvindo"
            return
        }

        do {
            transcribeGeneration += 1
            transcribeTask?.cancel()
            transcribeTask = nil
            editMonitor.cancel()
            try capture.start()
            isHandsFree = handsFree
            PillSound.play(handsFree ? .pinned : .action)
            phase = .listening
            statusLine = handsFree ? "Livre — toque fn para encerrar" : "Ouvindo"
            detectedLanguage = nil
            livePreview = ""
            if isCommandMode { statusLine = "Comando — diga o que fazer" }
            startPreview()
            startSilenceWatch()
        } catch {
            phase = .failed
            errorMessage = error.localizedDescription
            statusLine = error.localizedDescription
        }
    }

    private func stopListening(transcribe: Bool, keepVisible: Bool) {
        doubleTapWork?.cancel()
        ignoreNextFnRelease = false
        isHandsFree = false
        guard phase == .listening else {
            if !keepVisible { scheduleHide() }
            return
        }

        stopPreview()
        stopSilenceWatch()
        let commandMode = isCommandMode
        isCommandMode = false
        let stoppedAt = Date()
        let frozenPreview = livePreview
        waveform = Array(repeating: 0, count: 48)

        guard transcribe else {
            _ = capture.stop()
            livePreview = ""
            phase = .ready
            statusLine = "Segure fn, ou toque duas vezes"
            Task { await whisper.cancelPreview() }
            if !keepVisible { scheduleHide() }
            return
        }

        phase = .transcribing
        livePreview = ""
        statusLine = ""
        transcribeGeneration += 1
        let generation = transcribeGeneration
        let previewText = TranscriptCleaner.clean(frozenPreview)

        let startedAt = listeningStartedAt ?? stoppedAt
        transcribeTask = Task { [weak self] in
            guard let self else { return }
            // The mic delivers audio ~100–300 ms late and people release fn on the last
            // syllable: keep recording briefly so the final word is not cut.
            try? await Task.sleep(nanoseconds: UInt64(self.tailGrace * 1_000_000_000))
            guard generation == self.transcribeGeneration else {
                // Cancelled (Esc) during the grace: release the mic unless a new recording owns it.
                if self.phase != .listening { _ = self.capture.stop() }
                return
            }
            let samples = self.capture.stop()
            let firstAudioDelay = self.capture.firstAudioDelay
            guard !Task.isCancelled else { return }
            DecodeTrace.shared.reset()
            let decodeStarted = Date()

            do {
                let engine = self.whisper
                let languages = self.enabledLanguages
                let dictionary = SettingsStore.shared.customDictionary
                let result: (text: String, language: String?)
                do {
                    result = try await Deadline.run(
                        seconds: Deadline.transcription(forSamples: samples.count)
                    ) {
                        try await engine.transcribe(
                            samples: samples,
                            languages: languages,
                            dictionary: dictionary
                        )
                    }
                } catch is Deadline.Expired {
                    // A stuck decode must never hang the pill; fall back to the live preview.
                    guard !previewText.isEmpty else {
                        throw TranscriptionTimeout()
                    }
                    result = (previewText, nil)
                }
                guard generation == self.transcribeGeneration, !Task.isCancelled else { return }
                var text = TranscriptCleaner.clean(result.text)
                if text.isEmpty, !previewText.isEmpty {
                    text = previewText
                }
                if commandMode {
                    await self.runCommand(text, generation: generation, raw: result.text, language: result.language, stoppedAt: stoppedAt)
                    return
                }
                let snippet = Snippets.match(text, in: Snippets.parse(self.snippetsText))
                if let snippet {
                    text = snippet
                } else if !text.isEmpty {
                    text = DictionaryCorrector.apply(
                        text,
                        dictionary: SettingsStore.shared.customDictionary
                    )
                    text = SpellCorrector.apply(
                        text,
                        languageCodes: Self.spellCodes(for: self.enabledLanguages)
                    )
                    if self.aiCleanupEnabled && TranscriptRefiner.onDeviceAvailable {
                        text = await TranscriptRefiner.refine(
                            text,
                            dictionary: SettingsStore.shared.customDictionary,
                            languages: self.enabledLanguages,
                            useOnDevice: true,
                            context: self.insertionContext
                        )
                        text = DictionaryCorrector.apply(
                            text,
                            dictionary: SettingsStore.shared.customDictionary
                        )
                        text = SpellCorrector.apply(
                            text,
                            languageCodes: Self.spellCodes(for: self.enabledLanguages)
                        )
                    }
                }
                guard generation == self.transcribeGeneration, !Task.isCancelled else { return }
                let span = SpeechSegmenter.voicedSpan(in: samples)
                DictationTrace.save(DictationTrace.Record(
                    startedAt: startedAt,
                    engine: self.engineChoice.rawValue,
                    languages: self.enabledLanguages.map(\.rawValue).sorted(),
                    capturedSeconds: Double(samples.count) / AudioCapture.sampleRate,
                    firstAudioDelayMs: firstAudioDelay.map { Int($0 * 1000) },
                    tailGraceMs: Int(self.tailGrace * 1000),
                    speechStartSeconds: span.map { Double($0.lowerBound) / AudioCapture.sampleRate },
                    speechEndSeconds: span.map { Double($0.upperBound) / AudioCapture.sampleRate },
                    engineText: result.text,
                    droppedSegments: DecodeTrace.shared.take(),
                    language: result.language,
                    final: text,
                    decodeMs: Int(Date().timeIntervalSince(decodeStarted) * 1000),
                    totalMs: Int(Date().timeIntervalSince(stoppedAt) * 1000)
                ), samples: samples)
                self.lastTranscript = text
                self.detectedLanguage = result.language
                if text.isEmpty {
                    self.statusLine = "Nada ouvido"
                    self.phase = .ready
                    if !keepVisible { self.scheduleHide(after: 1.8) }
                } else {
                    let onClipboard = await self.insertTranscript(
                        text,
                        raw: result.text,
                        language: result.language,
                        stoppedAt: stoppedAt,
                        learn: snippet == nil
                    )
                    guard generation == self.transcribeGeneration, !Task.isCancelled else { return }
                    self.statusLine = text
                    if onClipboard { self.pillNotice = "Também no clipboard — ⌘V" }
                    self.phase = .ready
                    if !keepVisible { self.scheduleHide(after: 1.6) }
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.transcribeGeneration else { return }
                self.errorMessage = error.localizedDescription
                self.statusLine = error.localizedDescription
                self.pillNotice = error.localizedDescription
                self.phase = .ready
                if !keepVisible { self.scheduleHide() }
            }
        }
    }

    private func startPreview() {
        previewPump?.cancel()
        previewPump = Task { [weak self] in
            guard let self else { return }
            await self.whisper.startPreview(languages: self.enabledLanguages)
            while !Task.isCancelled {
                guard self.phase == .listening else { return }
                await self.whisper.considerPreview(self.capture.snapshot())
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func stopPreview() {
        previewPump?.cancel()
        previewPump = nil
    }

    private static func spellCodes(for languages: Set<SpokenLanguage>) -> [String] {
        var codes: [String] = []
        if languages.contains(.english) { codes.append("en") }
        if languages.contains(.portuguese) { codes.append("pt_BR") }
        return codes.isEmpty ? ["en", "pt_BR"] : codes
    }

    private func rememberInsertionPoint() {
        insertionAnchor = FocusedField.snapshot()
        insertionContext = insertionAnchor.flatMap { anchor in
            ScreenContext.make(
                windowTitle: FocusedField.windowTitle(of: anchor),
                before: FocusedField.surroundings(of: anchor)?.before
            )
        }
        insertionTarget = insertionAnchor?.app
        if insertionTarget == nil
            || insertionTarget?.bundleIdentifier == Bundle.main.bundleIdentifier {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
                insertionTarget = front
            }
        }
    }

    private func cancelDictation() {
        switch phase {
        case .listening:
            stopListening(transcribe: false, keepVisible: false)
            statusLine = "Cancelado"
            pillNotice = "Cancelado"
        case .transcribing:
            transcribeGeneration += 1
            transcribeTask?.cancel()
            transcribeTask = nil
            phase = .ready
            statusLine = "Cancelado"
            pillNotice = "Cancelado"
            scheduleHide()
        default:
            break
        }
    }

    private func pasteLastTranscript() {
        let text = lastTranscript
        guard !text.isEmpty else { return }
        Task { await TextInserter.insert(text) }
    }

    /// Returns true when there was no text field, so the dictation was left on the clipboard.
    private func insertTranscript(
        _ rawText: String,
        raw: String,
        language: String?,
        stoppedAt: Date,
        learn: Bool = true
    ) async -> Bool {
        let dictionary = SettingsStore.shared.customDictionary
        let surroundings = insertionAnchor.flatMap { FocusedField.surroundings(of: $0) }
        let text = InsertionFit.apply(
            rawText,
            around: surroundings,
            style: InsertionStyle.forBundle(insertionTarget?.bundleIdentifier),
            keepCase: dictionary
        )
        let hasField = insertionAnchor != nil
        await TextInserter.insert(text, into: insertionAnchor, keepOnClipboard: !hasField)
        let historyID = DictationHistory.shared.record(
            app: insertionTarget?.localizedName ?? insertionTarget?.bundleIdentifier,
            language: language,
            raw: raw,
            cleaned: rawText,
            pasted: text,
            latencyMs: Int(Date().timeIntervalSince(stoppedAt) * 1000)
        )
        recentHistory = DictationHistory.shared.recent()
        guard learn, axGranted,
              insertionTarget?.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return !hasField
        }
        editMonitor.watch(
            pasted: text.trimmingCharacters(in: .whitespaces),
            pid: insertionTarget?.processIdentifier ?? insertionAnchor?.pid,
            dictionary: { SettingsStore.shared.customDictionary },
            onLearn: { [weak self] terms in
                self?.absorbLearnedSpellings(terms)
            },
            onSettled: { [weak self] edited in
                guard let historyID else { return }
                DictationHistory.shared.setEdited(edited, for: historyID)
                self?.recentHistory = DictationHistory.shared.recent()
            }
        )
        return !hasField
    }

    private func absorbLearnedSpellings(_ terms: [String]) {
        let known = DictionaryHint.parseList(dictionaryText)
        let fresh = LearningFilter.keep(terms).filter { term in
            !known.contains { $0.caseInsensitiveCompare(term) == .orderedSame }
        }
        let next = DictionaryHint.merging(fresh, into: dictionaryText)
        guard next != dictionaryText else { return }
        let added = DictionaryHint.parseList(next).filter { term in
            !known.contains { $0.caseInsensitiveCompare(term) == .orderedSame }
        }
        dictionaryText = next
        learnedTerms += added
    }

    func undoLastLearned() {
        guard let term = learnedTerms.popLast() else { return }
        dictionaryText = DictionaryHint.parseList(dictionaryText)
            .filter { $0.caseInsensitiveCompare(term) != .orderedSame }
            .joined(separator: ", ")
    }

    func copyFromHistory(_ entry: DictationHistory.Entry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.pasted.trimmingCharacters(in: .whitespaces), forType: .string)
    }

    func clearHistory() {
        DictationHistory.shared.clear()
        recentHistory = []
    }

    private func runCommand(
        _ instruction: String,
        generation: Int,
        raw: String,
        language: String?,
        stoppedAt: Date
    ) async {
        func finish(_ notice: String) {
            statusLine = notice
            pillNotice = notice
            phase = .ready
            scheduleHide(after: 2.2)
        }
        guard !instruction.isEmpty else { return finish("Nada ouvido") }
        guard let anchor = insertionAnchor,
              let selection = FocusedField.selectedText(of: anchor) else {
            return finish("Selecione um texto antes do comando")
        }
        guard TranscriptRefiner.onDeviceAvailable else {
            return finish("Modo comando precisa do modelo do macOS 26")
        }
        guard let output = await TranscriptRefiner.runCommand(instruction, on: selection) else {
            return finish("O comando não funcionou. Tente de novo.")
        }
        guard generation == transcribeGeneration, !Task.isCancelled else { return }
        await TextInserter.insert(output, into: anchor)
        lastTranscript = output
        DictationHistory.shared.record(
            app: anchor.app?.localizedName,
            language: language,
            raw: raw,
            cleaned: instruction,
            pasted: output,
            latencyMs: Int(Date().timeIntervalSince(stoppedAt) * 1000),
            mode: "command"
        )
        recentHistory = DictationHistory.shared.recent()
        finish(instruction)
    }

    private func startSilenceWatch() {
        let now = Date()
        listeningStartedAt = now
        lastVoiceAt = now
        silenceWarning = false
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSilence() }
        }
    }

    private func stopSilenceWatch() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        silenceWarning = false
    }

    private func checkSilence() {
        guard phase == .listening, let started = listeningStartedAt else {
            stopSilenceWatch()
            return
        }
        let now = Date()
        if now.timeIntervalSince(started) >= maxRecording {
            stopListening(transcribe: true, keepVisible: false)
            return
        }
        let quiet = now.timeIntervalSince(lastVoiceAt ?? started)
        if isHandsFree, quiet >= handsFreeSilenceStop {
            stopListening(transcribe: true, keepVisible: false)
            return
        }
        silenceWarning = quiet >= silenceWarnAfter
    }

    private func scheduleHide(after delay: TimeInterval = 0.85) {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isHandsFree, !self.isPlacementMode else { return }
            self.pill?.hide()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func ensureReady(force: Bool = false) async {
        refreshPermissions()
        guard micGranted else {
            if SettingsStore.shared.hasCompletedOnboarding {
                phase = .needsPermissions
                statusLine = "Permita o microfone."
            }
            return
        }

        if !force, engineReady, phase == .ready || phase == .listening { return }

        engineReady = false
        phase = .downloading
        statusLine = "Preparando o reconhecimento de voz…"
        downloadProgress = 0

        let engine = whisper
        do {
            try await engine.load(model: modelChoice, languages: enabledLanguages) { [weak self] progress, message in
                Task { @MainActor in
                    // Late ticks must not overwrite `.ready`/`.failed` once load has returned.
                    guard let self, self.phase == .downloading || self.phase == .loading else { return }
                    self.downloadProgress = progress
                    self.statusLine = message
                    self.phase = progress < 0.75 ? .downloading : .loading
                }
            }
            guard engine === whisper else { return }
            engineReady = true
            phase = .ready
            statusLine = "Segure fn, ou toque duas vezes"
            TranscriptRefiner.prewarm()
        } catch {
            guard engine === whisper else { return }
            phase = .failed
            errorMessage = error.localizedDescription
            statusLine = engineChoice == .apple
                ? "O Ditado do Mac não funcionou: \(error.localizedDescription)"
                : "Não deu para preparar o reconhecimento de voz."
        }
    }
}

enum OnboardingStep: Int, CaseIterable {
    case welcome
    case microphone
    case accessibility
    case keyboard
    case language
    case gestures
    case placePill
    case model
    case ready

    var title: String {
        switch self {
        case .welcome: return "Falar, sem nuvem"
        case .microphone: return "Microfone"
        case .accessibility: return "Acessibilidade"
        case .keyboard: return "A tecla fn"
        case .language: return "Idioma"
        case .gestures: return "Dois jeitos de ditar"
        case .placePill: return "Lugar da pill"
        case .model: return "Modelo local"
        case .ready: return "Pronto"
        }
    }
}
