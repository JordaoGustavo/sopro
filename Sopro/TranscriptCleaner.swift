import Foundation

enum TranscriptionPolicy {
    /// Greedy only. Hot retries are how Whisper turns a weak window into fluent nonsense.
    static let temperatureFallbackCount = 0
    static let previewFallbackCount = 0
    static let logProbThreshold: Float = -0.8
    static let compressionRatioThreshold: Float = 2.2
    static let noSpeechThreshold: Float = 0.6
    static let minSegmentLogprob: Float = -1.2
    /// Off. With no temperature fallback, a hesitant first token ("Cara, …") ended the
    /// window with no text, and a 28 s chunk came back empty.
    static let firstTokenLogProbThreshold: Float? = nil
    /// WhisperKit default is 1.0s; 0.2 kept too much padded silence at the window tail.
    static let windowClipTime: Float = 0.6
    /// Whisper's native window is 30s. 4s slices were cutting clauses mid-thought
    /// and locking the wrong language on English loanwords (board, card, link).
    /// Split mixed speech on pauses, not on a timer.
    static let bilingualMaxChunkSeconds: Double = 28
    static let bilingualOverlapSeconds: Double = 0.4
    static let languageHoldMargin: Float = 0.28
}

enum DecodeAheadPolicy {
    static let minNewSeconds: Double = 1.0

    static var minNewSamples: Int { Int(minNewSeconds * AudioCapture.sampleRate) }

    static func shouldDecode(lastDecodedCount: Int, total: Int) -> Bool {
        total - lastDecodedCount >= minNewSamples
    }

    static func shouldReuse(
        decodedCount: Int,
        total: Int,
        hasText: Bool,
        mixedLanguages: Bool = false
    ) -> Bool {
        _ = mixedLanguages
        return hasText
            && decodedCount > 0
            && total >= decodedCount
            && total - decodedCount < minNewSamples
    }

    /// Key-up must not skip a trailing word (~0.5–1s). Preview may be 1s stale; the final pass is not.
    static let finalMaxGapSeconds: Double = 0.15

    static var finalMaxGapSamples: Int { Int(finalMaxGapSeconds * AudioCapture.sampleRate) }

    static func shouldReuseFinal(decodedCount: Int, total: Int, hasText: Bool) -> Bool {
        hasText
            && decodedCount > 0
            && total >= decodedCount
            && total - decodedCount < finalMaxGapSamples
    }
}

/// After a preview paste, only insert what the final pass added at the end.
/// A wholly different rewrite must not paste again.
enum TranscriptFollowUp {
    static func extraToInsert(preview: String, final: String) -> String? {
        let p = words(preview)
        let f = words(final)
        guard !p.isEmpty, !f.isEmpty else { return nil }
        if equalFold(p, f) { return nil }

        var index = 0
        while index < p.count, index < f.count,
              fold(p[index]) == fold(f[index])
                || isInflection(fold(p[index]), fold(f[index])) {
            index += 1
        }
        if index == p.count, index < f.count {
            return f[index...].joined(separator: " ")
        }

        let minSuffix = min(2, p.count)
        for length in stride(from: p.count, through: minSuffix, by: -1) {
            let needle = p.suffix(length).map(fold)
            guard let found = lastIndex(of: needle, in: f.map(fold)) else { continue }
            let rest = Array(f[(found + length)...])
            if rest.isEmpty || rest.count > 12 { continue }
            return rest.joined(separator: " ")
        }
        return nil
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private static func fold(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    private static func equalFold(_ left: [String], _ right: [String]) -> Bool {
        left.count == right.count && zip(left, right).allSatisfy {
            fold($0) == fold($1) || isInflection(fold($0), fold($1))
        }
    }

    private static func isInflection(_ left: String, _ right: String) -> Bool {
        if left == right { return true }
        if left + "s" == right || right + "s" == left { return true }
        if left + "es" == right || right + "es" == left { return true }
        return false
    }

    private static func lastIndex(of needle: [String], in haystack: [String]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in stride(from: haystack.count - needle.count, through: 0, by: -1) {
            var ok = true
            for offset in 0..<needle.count where haystack[start + offset] != needle[offset] {
                ok = false
                break
            }
            if ok { return start }
        }
        return nil
    }
}

enum CleanupGuard {
    static func isLightEdit(original: String, cleaned: String) -> Bool {
        let source = words(original)
        let dest = words(cleaned)
        guard !source.isEmpty else { return dest.isEmpty }
        if source.map(fold) == dest.map(fold) { return true }
        return aligned(source.map(fold), dest.map(fold))
    }

    private static let expansions: [String: [String]] = [
        "wanna": ["want", "to"],
        "gonna": ["going", "to"],
        "gotta": ["got", "to"],
        "i'm": ["i", "am"],
        "we're": ["we", "are"],
        "it's": ["it", "is"]
    ]

    private static func aligned(_ source: [String], _ dest: [String]) -> Bool {
        var i = 0
        var j = 0
        while i < source.count, j < dest.count {
            if source[i] == dest[j] || isInflection(source[i], dest[j]) {
                i += 1
                j += 1
                continue
            }
            if let expansion = expansions[source[i]],
               j + expansion.count <= dest.count,
               Array(dest[j..<(j + expansion.count)]) == expansion {
                i += 1
                j += expansion.count
                continue
            }
            if let expansion = expansions[dest[j]],
               i + expansion.count <= source.count,
               Array(source[i..<(i + expansion.count)]) == expansion {
                i += expansion.count
                j += 1
                continue
            }
            return false
        }
        return i == source.count && j == dest.count
    }

    private static func isInflection(_ left: String, _ right: String) -> Bool {
        if left == right { return true }
        if left + "s" == right || right + "s" == left { return true }
        if left + "es" == right || right + "es" == left { return true }
        return isCloseSpelling(left, right)
    }

    /// Lets cleanup fix Apple dictation typos (`triing` → `trying`) without
    /// treating a rewrite as a light edit.
    private static func isCloseSpelling(_ left: String, _ right: String) -> Bool {
        guard left.count >= 4, right.count >= 4 else { return false }
        let distance = spellingDistance(left, right)
        if distance <= 1 { return true }
        return distance == 2 && max(left.count, right.count) >= 6
    }

    private static func spellingDistance(_ left: String, _ right: String) -> Int {
        if left == right { return 0 }
        let a = Array(left)
        let b = Array(right)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private static func fold(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }
}

enum DictationReplace {
    static func updatedField(current: String, original: String, cleaned: String) -> String? {
        guard !original.isEmpty, original != cleaned else { return nil }
        if current == original { return cleaned }
        if current.hasPrefix(original) {
            return cleaned + String(current.dropFirst(original.count))
        }
        if current.hasSuffix(original) {
            return String(current.dropLast(original.count)) + cleaned
        }
        return nil
    }
}

enum TranscriptCleaner {
    private static let junk = [
        "obrigado por assistir",
        "thanks for watching",
        "thank you for watching",
        "inscreva-se no canal",
        "like and subscribe",
        "legendas pela comunidade",
        "legendas pela amara.org",
        "subtitles by the amara.org",
        "www.youtube.com",
        "transcrição automática",
        "closed captions"
    ]

    private static let exactHallucinations: Set<String> = [
        "you",
        "you you",
        "thank you",
        "thanks",
        "thanks for watching",
        ".",
        "...",
        "♪",
        "[music]",
        "[applause]"
    ]

    static func clean(_ raw: String, capitalize: Bool = true) -> String {
        var text = raw
            .replacingOccurrences(of: "…", with: " ")
            .replacingOccurrences(of: #"\.{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let lowered = text.lowercased()
        for phrase in junk where lowered.contains(phrase) {
            text = text.replacingOccurrences(of: phrase, with: "", options: [.caseInsensitive])
        }

        text = collapseRepeatedPhrases(text)
        text = pruneLightRuns(text)
        text = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:"))

        let normalized = text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if exactHallucinations.contains(normalized) {
            return ""
        }
        if isWordSalad(text) {
            return ""
        }

        guard !text.isEmpty else { return "" }
        if capitalize {
            return text.prefix(1).uppercased() + text.dropFirst()
        }
        return text
    }

    /// Drops Input/Output/Original text labels the cleanup model sometimes echoes.
    /// Leaves the phrase when it is part of a real sentence.
    static func stripRefinerChrome(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), let end = text.range(of: "```", options: .backwards),
           end.lowerBound > text.startIndex {
            let inner = text[text.index(text.startIndex, offsetBy: 3)..<end.lowerBound]
            text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.contains("<transcript>") || text.contains("</transcript>") {
            text = text.replacingOccurrences(
                of: #"(?is)</?transcript>"#,
                with: "",
                options: .regularExpression
            )
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        text = text.replacingOccurrences(
            of: #"(?im)^\s*(original text|input|output|cleaned(?: transcript)?|transcript)\s*:\s*"#,
            with: "",
            options: .regularExpression
        )

        let prefixes = [
            "punctuated dictation:",
            "cleaned dictation:",
            "original text:",
            "cleaned:",
            "output:",
            "input:"
        ]
        let lowered = text.lowercased()
        if let prefix = prefixes.first(where: { lowered.hasPrefix($0) }) {
            text = String(text.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func shouldKeepSegment(text: String, avgLogprob: Float, compressionRatio: Float) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if compressionRatio > TranscriptionPolicy.compressionRatioThreshold { return false }
        if avgLogprob < TranscriptionPolicy.minSegmentLogprob { return false }
        let words = tokens(in: trimmed).map { fold($0) }.filter { !$0.isEmpty }
        let content = words.filter { !isLightWord($0) }
        if content.isEmpty && words.count >= 3 { return false }
        if isWordSalad(trimmed) { return false }
        return true
    }

    /// Whisper pads every window to 30s and, without a working no-speech head,
    /// fills the gap with English function words around a few real keywords.
    static func isWordSalad(_ text: String) -> Bool {
        let words = tokens(in: text).map { fold($0) }.filter { !$0.isEmpty }
        guard words.count >= 10 else { return false }
        // Long function-word runs alone are normal English ("that we can do in our").
        // Salad also has pairs no sentence produces ("to in", "with the at").
        guard hasUngrammaticalRun(words) else { return false }

        let light = words.map { isLightWord($0) }
        let lightCount = light.filter { $0 }.count
        let ratio = Float(lightCount) / Float(words.count)

        var maxRun = 0
        var run = 0
        var longRuns = 0
        for flag in light {
            if flag {
                run += 1
                maxRun = max(maxRun, run)
            } else {
                if run >= 5 { longRuns += 1 }
                run = 0
            }
        }
        if run >= 5 { longRuns += 1 }

        let content = Set(words.enumerated().compactMap { light[$0.offset] ? nil : $0.element })
        if maxRun >= 6 { return true }
        if longRuns >= 2 && ratio >= 0.58 { return true }
        if ratio >= 0.72 && content.count <= 8 && words.count >= 16 { return true }
        return false
    }

    /// Drops hallucination bridges like "and us with the at their" while keeping
    /// short grammar around real words ("the home screen", "he sent the message").
    static func pruneLightRuns(_ text: String) -> String {
        let words = tokens(in: text)
        guard !words.isEmpty else { return text }
        // Real English is full of runs like "to me what is this". Only text that also has
        // a run no sentence produces ("to in was", "with the at their") is glue salad.
        guard hasUngrammaticalRun(words) else { return text }
        var kept: [String] = []
        var index = 0
        while index < words.count {
            if isLightWord(fold(words[index])) {
                var end = index
                while end < words.count && isLightWord(fold(words[end])) {
                    end += 1
                }
                if end - index < 4 {
                    kept.append(contentsOf: words[index..<end])
                }
                index = end
            } else {
                kept.append(words[index])
                index += 1
            }
        }
        return kept.joined(separator: " ")
    }

    private static let prepositions: Set<String> = [
        "to", "in", "on", "at", "of", "for", "with", "from", "by", "like", "into", "about"
    ]
    private static let determiners: Set<String> = [
        "the", "a", "an", "their", "his", "her", "my", "our", "its"
    ]

    /// Preposition→preposition, determiner→preposition and determiner→determiner never
    /// occur in a real sentence; Whisper's glue salad is full of them.
    static func isUngrammaticalRun(_ run: [String]) -> Bool {
        let folded = run.map { fold($0) }
        for (left, right) in zip(folded, folded.dropFirst()) {
            let leftGlue = prepositions.contains(left) || determiners.contains(left)
            if !leftGlue { continue }
            if prepositions.contains(left), prepositions.contains(right) { return true }
            if determiners.contains(left), prepositions.contains(right) || determiners.contains(right) {
                return true
            }
        }
        return false
    }

    private static func hasUngrammaticalRun(_ words: [String]) -> Bool {
        var index = 0
        while index < words.count {
            guard isLightWord(fold(words[index])) else { index += 1; continue }
            var end = index
            while end < words.count && isLightWord(fold(words[end])) { end += 1 }
            if end - index >= 4, isUngrammaticalRun(Array(words[index..<end])) { return true }
            index = end
        }
        return false
    }

    static func isRunawayRepetition(_ text: String) -> Bool {
        let words = tokens(in: text)
        guard words.count >= 12 else { return false }
        for length in 2...4 {
            guard words.count >= length * 4 else { continue }
            let phrase = words.suffix(length)
            var copies = 0
            var index = words.count
            while index >= length {
                let slice = words[(index - length)..<index]
                if phrasesMatch(slice, phrase) {
                    copies += 1
                    index -= length
                } else {
                    break
                }
            }
            if copies >= 4 { return true }
        }
        return false
    }

    private static func collapseRepeatedPhrases(_ text: String) -> String {
        var words = tokens(in: text)
        guard !words.isEmpty else { return text }
        let maxLength = min(8, words.count / 2)
        guard maxLength >= 1 else { return text }
        for length in stride(from: maxLength, through: 1, by: -1) {
            words = collapseConsecutive(words, length: length)
        }
        return words.joined(separator: " ")
    }

    private static func collapseConsecutive(_ words: [String], length: Int) -> [String] {
        var kept: [String] = []
        var index = 0
        while index < words.count {
            guard index + length * 2 <= words.count else {
                kept.append(contentsOf: words[index...])
                break
            }
            let phrase = words[index..<(index + length)]
            var next = index + length
            var copies = 1
            while next + length <= words.count,
                  phrasesMatch(phrase, words[next..<(next + length)]) {
                copies += 1
                next += length
            }
            if copies >= 2 {
                kept.append(contentsOf: phrase)
                index = next
            } else {
                kept.append(words[index])
                index += 1
            }
        }
        return kept
    }

    private static func tokens(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private static func fold(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    private static func isLightWord(_ word: String) -> Bool {
        lightWords.contains(word)
    }

    private static let lightWords: Set<String> = [
        "a", "an", "the", "to", "in", "on", "at", "of", "for", "with", "from", "by", "as",
        "is", "was", "were", "are", "be", "been", "being", "am",
        "do", "does", "did", "doing", "done",
        "have", "has", "had", "having",
        "and", "or", "but", "if", "so", "then", "than", "that", "this", "these", "those",
        "it", "its", "it's", "he", "she", "they", "we", "you", "i", "me", "my", "his", "her",
        "their", "our", "us", "them", "who", "what", "which", "when", "where", "why", "how",
        "not", "no", "nor", "yet", "just", "only", "also", "like", "there", "here", "about",
        "into", "over", "after", "before", "out", "up", "down", "off", "own", "other",
        "another", "such", "some", "any", "each", "both", "few", "more", "most", "too", "very",
        "can", "will", "would", "should", "could", "may", "might", "must",
        "uh", "um", "ah", "oh", "hmm", "er", "yeah", "yes", "well",
        "know", "thing", "things", "form", "way", "kind", "sort", "stuff",
        "he's", "she's", "they're", "we're", "i'm", "that's", "what's", "don't",
        "o", "os", "as", "um", "uma", "uns", "umas", "de", "do", "da", "dos", "das",
        "em", "no", "na", "nos", "nas", "que", "e", "ou", "mas", "se",
        "eu", "tu", "ele", "ela", "nós", "eles", "elas", "me", "te", "lhe",
        "meu", "minha", "seu", "sua", "nosso", "esta", "este", "isso", "isto",
        "aqui", "ali", "então", "como", "quando", "onde", "porque", "por", "para",
        "com", "sem", "sobre", "até", "já", "só", "também", "não", "sim", "né",
        "tá", "tipo", "aí", "pois", "pra", "pro", "eh", "assim", "bem", "muito",
        "todo", "toda", "todos", "todas", "outro", "outra", "outros", "outras",
        "tava", "estava", "estou", "é", "foi", "ser", "ter", "vai", "vou",
        "coisa", "coisas", "gente"
    ]

    private static func phrasesMatch<S1: Sequence, S2: Sequence>(_ left: S1, _ right: S2) -> Bool
        where S1.Element == String, S2.Element == String
    {
        var rhs = right.makeIterator()
        for word in left {
            guard let other = rhs.next(),
                  word.compare(other, options: .caseInsensitive) == .orderedSame else {
                return false
            }
        }
        return rhs.next() == nil
    }
}

/// OpenWhispr-style deterministic polish for when the cleanup LLM is off.
/// Spoken punctuation and strong self-correction markers only — filler
/// stripping stays with the on-device model so "tipo assim" is not gutted.
enum DictationPolish {
    private static let markers = [
        "scratch that",
        "não espera",
        "no wait",
        "wait no",
        "i meant",
        "digo"
    ]

    private static let punctuation: [(String, String)] = [
        ("ponto de interrogação", "?"),
        ("ponto de exclamação", "!"),
        ("exclamation point", "!"),
        ("exclamation mark", "!"),
        ("question mark", "?"),
        ("ponto final", "."),
        ("ponto e vírgula", ";"),
        ("nova linha", "\n"),
        ("new line", "\n"),
        ("dois pontos", ":"),
        ("newline", "\n"),
        ("vírgula", ","),
        ("semicolon", ";"),
        ("colon", ":")
    ]

    static func apply(_ raw: String) -> String {
        var text = applySelfCorrections(raw)
        text = applySpokenPunctuation(text)
        return text
            .replacingOccurrences(of: #"\s+\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: #"[^\S\n]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func applySelfCorrections(_ raw: String) -> String {
        var words = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard words.count >= 3 else { return raw }

        var index = 0
        while index < words.count {
            guard let matchCount = marker(at: index, in: words) else {
                index += 1
                continue
            }
            if matchCount == 1,
               words[index].caseInsensitiveCompare("digo") == .orderedSame,
               index + 1 < words.count,
               words[index + 1].trimmingCharacters(in: .punctuationCharacters)
                .caseInsensitiveCompare("que") == .orderedSame {
                index += 1
                continue
            }

            let discard = min(1, index)
            let keepFrom = index + matchCount
            guard keepFrom < words.count, discard > 0 else {
                index += 1
                continue
            }
            words.removeSubrange((index - discard)..<keepFrom)
            index = max(0, index - discard)
        }
        return words.joined(separator: " ")
    }

    static func applySpokenPunctuation(_ raw: String) -> String {
        var text = raw
        for (spoken, symbol) in punctuation {
            text = replacePhrase(spoken, with: symbol, in: text)
        }
        text = replacePhrase("comma", with: ",", in: text)
        if let range = text.range(
            of: #"\speriod\s*$"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            text.replaceSubrange(range, with: ".")
        }
        return text
    }

    private static func marker(at index: Int, in words: [String]) -> Int? {
        for marker in markers {
            let parts = marker.split(separator: " ").map(String.init)
            guard index + parts.count <= words.count else { continue }
            var ok = true
            for offset in 0..<parts.count {
                let token = words[index + offset]
                    .trimmingCharacters(in: .punctuationCharacters)
                if token.caseInsensitiveCompare(parts[offset]) != .orderedSame {
                    ok = false
                    break
                }
            }
            if ok { return parts.count }
        }
        return nil
    }

    private static func replacePhrase(_ phrase: String, with replacement: String, in text: String) -> String {
        let pattern = "(?i)(?<=^|\\s)" + NSRegularExpression.escapedPattern(for: phrase) + "(?=\\s|$)"
        return text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
}

/// Whisper `prompt` is a comma-separated hint list. The decoder often recites
/// that list instead of the audio — same pathology OpenWhispr filters.
enum DictionaryHint {
    static func whisperPrompt(from words: [String]) -> String {
        let cleaned = words
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return cleaned.joined(separator: ", ")
    }

    static func parseList(_ raw: String) -> [String] {
        raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func merging(_ terms: [String], into raw: String, limit: Int = 200) -> String {
        var list = parseList(raw)
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { continue }
            if list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                continue
            }
            if list.count >= limit { break }
            list.append(trimmed)
        }
        return list.joined(separator: ", ")
    }

    static func isEcho(_ text: String, prompt: String) -> Bool {
        guard !prompt.isEmpty, !text.isEmpty else { return false }
        let normalizedText = fold(text)
        let normalizedPrompt = fold(prompt)
        if normalizedText == normalizedPrompt { return true }

        let textWords = words(in: normalizedText)
        let promptWords = Set(words(in: normalizedPrompt))
        guard !textWords.isEmpty, !promptWords.isEmpty else { return false }

        let uniqueText = Set(textWords)
        let overlap = uniqueText.intersection(promptWords).count
        let composition = Double(overlap) / Double(uniqueText.count)
        let coverage = Double(overlap) / Double(promptWords.count)
        if composition >= 0.9 && coverage >= 0.7 { return true }

        if composition >= 0.9 && continuesPromptShape(text, textWords: textWords, prompt: prompt) {
            return true
        }
        return false
    }

    private static func continuesPromptShape(
        _ text: String,
        textWords: [String],
        prompt: String
    ) -> Bool {
        var counts: [String: Int] = [:]
        for word in textWords {
            counts[word, default: 0] += 1
            if counts[word]! >= 3 { return true }
        }
        if text.range(of: #"[,、，]\s*$"#, options: .regularExpression) != nil,
           fold(text).count <= 30 {
            return true
        }
        return matchesConsecutiveTerms(textWords, prompt: prompt)
    }

    private static func matchesConsecutiveTerms(_ textWords: [String], prompt: String) -> Bool {
        var sequence: [(word: String, term: Int)] = []
        var termIndex = 0
        for term in prompt.split(whereSeparator: { $0 == "," || $0 == "、" || $0 == "，" }) {
            let normalized = fold(String(term))
            guard !normalized.isEmpty else { continue }
            for word in words(in: normalized) {
                sequence.append((word, termIndex))
            }
            termIndex += 1
        }
        guard textWords.count >= 1, sequence.count >= textWords.count else { return false }
        for start in 0...(sequence.count - textWords.count) {
            var offset = 0
            while offset < textWords.count,
                  sequence[start + offset].word == textWords[offset] {
                offset += 1
            }
            if offset == textWords.count {
                let span = sequence[start + textWords.count - 1].term - sequence[start].term + 1
                if span >= 3 { return true }
            }
        }
        return false
    }

    private static func fold(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func words(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
}

enum SpeechGate {
    static func hasVoice(_ samples: [Float], sampleRate: Double = AudioCapture.sampleRate) -> Bool {
        let frame = max(1, Int(sampleRate * 0.02))
        guard samples.count >= frame * 4 else { return false }

        let frames = VoiceActivity.voicedFrames(samples, sampleRate: sampleRate)
        guard !frames.isEmpty else { return false }
        let voiced = frames.filter { $0 }.count
        return Float(voiced) / Float(frames.count) >= 0.05
    }
}

struct TranscriptionTimeout: LocalizedError {
    var errorDescription: String? { "A transcrição demorou demais. Tente de novo." }
}

/// Bounds a decode so a stuck model can never hang the pill (Perssua's rule:
/// max(30s, 15× the audio), capped at 120s).
enum Deadline {
    struct Expired: Error {}

    static func transcription(forSamples count: Int, sampleRate: Double = AudioCapture.sampleRate) -> Double {
        let audioSeconds = Double(count) / sampleRate
        return min(120, max(30, audioSeconds * 15))
    }

    /// Unstructured on purpose: a task group would still wait for a decode that ignores cancellation.
    static func run<T: Sendable>(
        seconds: Double,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = ResumeOnce<T>()
        return try await withCheckedThrowingContinuation { continuation in
            gate.continuation = continuation
            let work = Task {
                do { gate.resume(with: .success(try await operation())) }
                catch { gate.resume(with: .failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.resume(with: .failure(Expired())) {
                    work.cancel()
                }
            }
        }
    }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    var continuation: CheckedContinuation<T, Error>?

    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
        return pending != nil
    }
}
