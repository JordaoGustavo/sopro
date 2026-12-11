import Foundation

/// Say a trigger phrase on its own, get the saved text. One per line: `trigger = expansion`.
/// A literal `\n` in the expansion becomes a line break.
enum Snippets {
    struct Entry: Equatable {
        let trigger: String
        let expansion: String
    }

    static func parse(_ raw: String) -> [Entry] {
        raw.split(whereSeparator: \.isNewline).compactMap { line in
            guard let split = line.firstIndex(of: "=") else { return nil }
            let trigger = line[..<split].trimmingCharacters(in: .whitespaces)
            let expansion = line[line.index(after: split)...]
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\\n", with: "\n")
            guard !normalize(trigger).isEmpty, !expansion.isEmpty else { return nil }
            return Entry(trigger: trigger, expansion: expansion)
        }
    }

    /// The whole utterance must be the trigger, so a snippet never fires mid-sentence.
    static func match(_ utterance: String, in entries: [Entry]) -> String? {
        let spoken = normalize(utterance)
        guard !spoken.isEmpty else { return nil }
        return entries.first { normalize($0.trigger) == spoken }?.expansion
    }

    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let kept = folded.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}

/// Words too common to be worth learning as a "spelling" from an edit.
enum LearningFilter {
    static let stopwords: Set<String> = [
        "the", "and", "for", "but", "not", "you", "are", "was", "with", "that", "this", "have",
        "from", "they", "will", "what", "when", "your", "can", "just", "then", "than", "there",
        "their", "about", "would", "could", "should", "into", "also", "very", "some", "here",
        "que", "não", "nao", "uma", "para", "com", "por", "mais", "como", "mas", "foi", "ele",
        "ela", "isso", "esse", "essa", "este", "esta", "dos", "das", "nos", "nas", "pelo",
        "pela", "seu", "sua", "meu", "minha", "tem", "ser", "vai", "aqui", "ainda", "também",
        "tambem", "muito", "quando", "onde", "porque", "então", "entao", "agora", "depois"
    ]

    static func keep(_ terms: [String]) -> [String] {
        terms.filter { term in
            let folded = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return folded.count >= 3 && !stopwords.contains(folded)
        }
    }
}

/// What's on screen around the caret, trimmed for the cleanup prompt.
enum ScreenContext {
    static func make(windowTitle: String?, before: String?, limit: Int = 300) -> String? {
        var parts: [String] = []
        if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            parts.append("Window: \(title.prefix(120))")
        }
        if let before = before?.trimmingCharacters(in: .whitespacesAndNewlines), !before.isEmpty {
            parts.append("Text before the cursor: \(before.suffix(limit))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}
