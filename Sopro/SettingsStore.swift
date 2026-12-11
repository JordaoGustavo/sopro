import Foundation
import AppKit

@MainActor
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard

    var enabledLanguages: Set<SpokenLanguage> {
        get {
            if let stored = defaults.stringArray(forKey: "enabledLanguages") {
                let parsed = Set(stored.compactMap(SpokenLanguage.init(rawValue:)))
                return parsed.isEmpty ? [.portuguese] : parsed
            }
            if defaults.string(forKey: "language") == "english" {
                return [.english]
            }
            return [.portuguese, .english]
        }
        set {
            let value = newValue.isEmpty ? Set<SpokenLanguage>([.portuguese]) : newValue
            defaults.set(value.map(\.rawValue).sorted(), forKey: "enabledLanguages")
        }
    }

    var model: WhisperModelOption {
        get { WhisperModelOption(rawValue: defaults.string(forKey: "model") ?? "") ?? .turbo }
        set { defaults.set(newValue.rawValue, forKey: "model") }
    }

    var engine: TranscriptionEngine {
        get { TranscriptionEngine(rawValue: defaults.string(forKey: "engine") ?? "") ?? .whisper }
        set { defaults.set(newValue.rawValue, forKey: "engine") }
    }

    var aiCleanupEnabled: Bool {
        get {
            if defaults.object(forKey: "aiCleanupEnabled") == nil { return true }
            return defaults.bool(forKey: "aiCleanupEnabled")
        }
        set { defaults.set(newValue, forKey: "aiCleanupEnabled") }
    }

    var customDictionary: [String] {
        DictionaryHint.parseList(dictionaryText)
    }

    var dictionaryText: String {
        get { defaults.string(forKey: "dictionaryText") ?? "" }
        set { defaults.set(newValue, forKey: "dictionaryText") }
    }

    var snippetsText: String {
        get { defaults.string(forKey: "snippetsText") ?? "" }
        set { defaults.set(newValue, forKey: "snippetsText") }
    }

    /// Words learned from edits, newest last, so the last 50 can be undone.
    var learnedTerms: [String] {
        get { defaults.stringArray(forKey: "learnedTerms") ?? [] }
        set { defaults.set(Array(newValue.suffix(50)), forKey: "learnedTerms") }
    }

    var hasCompletedOnboarding: Bool {
        get { defaults.bool(forKey: "hasCompletedOnboarding") }
        set { defaults.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    var keyboardStepAcknowledged: Bool {
        get { defaults.bool(forKey: "keyboardStepAcknowledged") }
        set { defaults.set(newValue, forKey: "keyboardStepAcknowledged") }
    }

    var onboardingStep: OnboardingStep {
        get { OnboardingStep(rawValue: defaults.integer(forKey: "onboardingStep")) ?? .welcome }
        set { defaults.set(newValue.rawValue, forKey: "onboardingStep") }
    }

    var hasCustomPillPosition: Bool {
        get { defaults.bool(forKey: "hasCustomPillPosition") }
        set { defaults.set(newValue, forKey: "hasCustomPillPosition") }
    }

    var pillOrigin: NSPoint? {
        get {
            guard hasCustomPillPosition,
                  defaults.object(forKey: "pillX") != nil
            else { return nil }
            return NSPoint(
                x: defaults.double(forKey: "pillX"),
                y: defaults.double(forKey: "pillY")
            )
        }
        set {
            guard let newValue else {
                hasCustomPillPosition = false
                return
            }
            defaults.set(newValue.x, forKey: "pillX")
            defaults.set(newValue.y, forKey: "pillY")
            hasCustomPillPosition = true
        }
    }
}
