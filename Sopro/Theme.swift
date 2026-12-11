import SwiftUI

enum Palette {
    static let void = Color(red: 0.09, green: 0.09, blue: 0.10)
    static let bar = Color(red: 0.18, green: 0.18, blue: 0.19)
    static let well = Color(red: 0.22, green: 0.22, blue: 0.23)
    static let ink = Color.white
    static let mute = Color.white.opacity(0.55)
    static let live = Color(red: 0.62, green: 0.86, blue: 0.82)
}

enum SpokenLanguage: String, CaseIterable, Identifiable, Sendable {
    case portuguese
    case english

    var id: String { rawValue }

    var whisperCode: String {
        switch self {
        case .portuguese: return "pt"
        case .english: return "en"
        }
    }

    var menuTitle: String {
        switch self {
        case .portuguese: return "Português"
        case .english: return "English"
        }
    }

    var chip: String {
        switch self {
        case .portuguese: return "PT"
        case .english: return "EN"
        }
    }

    /// Whisper often ranks Spanish above Brazilian Portuguese.
    var aliases: [String] {
        switch self {
        case .portuguese: return ["pt", "es", "gl", "ca"]
        case .english: return ["en"]
        }
    }

    /// Locale handed to Apple's `DictationTranscriber`.
    var appleLocaleIdentifier: String {
        switch self {
        case .portuguese: return "pt-BR"
        case .english: return "en-US"
        }
    }

    static func label(for enabled: Set<SpokenLanguage>) -> String {
        let ordered = SpokenLanguage.allCases.filter { enabled.contains($0) }
        if ordered.count > 1 {
            return ordered.map(\.chip).joined(separator: " + ")
        }
        return ordered.first?.menuTitle ?? "Português"
    }

    static func help(for enabled: Set<SpokenLanguage>) -> String {
        if enabled.count > 1 {
            return "Misto: cada trecho no idioma em que você falou"
        }
        return enabled.first?.menuTitle ?? "Português"
    }
}

enum TranscriptionEngine: String, CaseIterable, Identifiable {
    case whisper
    case apple

    var id: String { rawValue }

    var title: String {
        switch self {
        case .whisper: return "Sopro (recomendado)"
        case .apple: return "Ditado do Mac"
        }
    }

    var detail: String {
        switch self {
        case .whisper:
            return "Mais preciso. Entende português e inglês na mesma frase."
        case .apple:
            return "Mais leve, sem download. Um idioma por vez."
        }
    }

    /// Apple's system Dictation ships with macOS 26; older systems only have Whisper.
    static var appleAvailable: Bool {
        if #available(macOS 26.0, *) {
            return AppleSpeechService.isSupported
        }
        return false
    }

    static let appleUnavailableHelp = "Precisa do macOS 26 ou mais novo."
}

enum WhisperModelOption: String, CaseIterable, Identifiable {
    case turbo = "large-v3-v20240930_turbo"
    case small = "small"
    case tiny = "tiny"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .turbo: return "Melhor qualidade (recomendado)"
        case .small: return "Mais leve"
        case .tiny: return "Só para testar"
        }
    }

    var detail: String {
        switch self {
        case .turbo: return "Download de ~630 MB, uma vez só. O melhor para português e inglês."
        case .small: return "Download de ~244 MB. Mais rápido, erra um pouco mais."
        case .tiny: return "Download de ~39 MB. Serve para ver o app funcionando."
        }
    }
}
