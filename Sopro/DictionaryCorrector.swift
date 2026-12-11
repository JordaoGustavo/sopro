import AppKit
import Foundation

/// After Whisper (and optional cleanup), rewrite near-misses to dictionary spellings.
/// N-grams glue spoken splits (`Charge B` → `ChargeBee`); Levenshtein + Soundex
/// catch phonetic misses. Exact folded matches still apply so `whisperkit` becomes
/// `WhisperKit`.
enum DictionaryCorrector {
    static let maxRelativeDistance = 0.18

    static func apply(_ text: String, dictionary: [String]) -> String {
        let terms = dictionary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty, !text.isEmpty else { return text }

        let keys = terms.enumerated().flatMap { index, term in
            matchKeys(for: term, index: index)
        }
        guard !keys.isEmpty else { return text }

        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { applyLine(String($0), terms: terms, keys: keys) }
            .joined(separator: "\n")
    }

    private static func applyLine(
        _ line: String,
        terms: [String],
        keys: [MatchKey]
    ) -> String {
        let words = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return line }

        var result: [String] = []
        var index = 0
        while index < words.count {
            var best: (count: Int, term: String, score: Double)?
            for n in stride(from: min(3, words.count - index), through: 1, by: -1) {
                let slice = Array(words[index..<(index + n)])
                if n > 1 {
                    if slice[0].matchKey.count < 3 { continue }
                    if slice.dropLast().contains(where: { !$0.punctuationSuffix.isEmpty }) {
                        continue
                    }
                }
                let candidate = slice.map(\.matchKey).joined()
                let allowSoundex = n == 1 || slice.dropFirst().allSatisfy { $0.matchKey.count == 1 }
                guard let hit = bestMatch(
                    candidate,
                    terms: terms,
                    keys: keys,
                    allowSoundex: allowSoundex
                ) else { continue }
                let better = best.map { hit.score < $0.score || (hit.score == $0.score && n < $0.count) } ?? true
                if better {
                    best = (n, hit.term, hit.score)
                }
            }

            if let best {
                let slice = Array(words[index..<(index + best.count)])
                let prefix = slice[0].punctuationPrefix
                let suffix = slice[best.count - 1].punctuationSuffix
                result.append(prefix + spelled(best.term, like: slice[0]) + suffix)
                index += best.count
            } else {
                result.append(words[index])
                index += 1
            }
        }
        return result.joined(separator: " ")
    }

    private static func bestMatch(
        _ candidate: String,
        terms: [String],
        keys: [MatchKey],
        allowSoundex: Bool
    ) -> (term: String, score: Double)? {
        guard candidate.isFuzzyKey, candidate.count <= 50 else { return nil }

        var bestTerm: String?
        var bestScore = Double.greatestFiniteMagnitude
        let candidateCount = candidate.count

        for key in keys {
            let customCount = key.value.count
            let maxCount = max(candidateCount, customCount)
            let lengthDelta = abs(candidateCount - customCount)
            let allowedDelta = max(Double(maxCount) * 0.25, 2)
            guard Double(lengthDelta) <= allowedDelta, maxCount > 0 else { continue }

            let edits = levenshtein(candidate, key.value)
            var score = Double(edits) / Double(maxCount)
            if allowSoundex,
               candidate.isSoundexKey,
               key.value.isSoundexKey,
               soundex(candidate) == soundex(key.value) {
                score *= 0.3
            }
            if score < maxRelativeDistance, score < bestScore {
                bestTerm = terms[key.termIndex]
                bestScore = score
            }
        }
        return bestTerm.map { ($0, bestScore) }
    }

    private static func matchKeys(for term: String, index: Int) -> [MatchKey] {
        var keys: [MatchKey] = []
        let primary = term.matchKey
        if primary.isFuzzyKey {
            keys.append(MatchKey(termIndex: index, value: primary))
        }
        if term.contains("&") {
            let expanded = term.replacingOccurrences(of: "&", with: " and ").matchKey
            if expanded.isFuzzyKey, expanded != primary {
                keys.append(MatchKey(termIndex: index, value: expanded))
            }
        }
        return keys
    }

    private static func spelled(_ replacement: String, like original: String) -> String {
        let letters = original.filter(\.isLetter)
        guard !letters.isEmpty, letters.allSatisfy(\.isUppercase) else {
            return replacement
        }
        return replacement.uppercased()
    }

    private struct MatchKey {
        let termIndex: Int
        let value: String
    }
}

/// Close spelling fixes from the system dictionary (`triing` → `trying`).
/// Only accepts a guess that is a near-miss so names and jargon stay intact.
enum SpellCorrector {
    static func apply(_ text: String, languageCodes: [String]) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return text }

        let codes = languageCodes.isEmpty ? ["en", "pt_BR"] : languageCodes
        let checker = NSSpellChecker.shared
        var result: [String] = []
        result.reserveCapacity(words.count)

        for word in words {
            result.append(corrected(word, checker: checker, languages: codes))
        }
        return result.joined(separator: " ")
    }

    private static func corrected(
        _ word: String,
        checker: NSSpellChecker,
        languages: [String]
    ) -> String {
        let core = word.strippingEdgePunctuation()
        guard core.count >= 4, core.contains(where: \.isLetter) else { return word }
        if core.allSatisfy(\.isUppercase) { return word }

        let nsWord = core as NSString
        let range = NSRange(location: 0, length: nsWord.length)

        let tag = NSSpellChecker.uniqueSpellDocumentTag()
        defer { NSSpellChecker.shared.closeSpellDocument(withTag: tag) }

        for language in languages {
            checker.setLanguage(language)
            let misspelled = checker.checkSpelling(
                of: core,
                startingAt: 0,
                language: language,
                wrap: false,
                inSpellDocumentWithTag: tag,
                wordCount: nil
            )
            if misspelled.location == NSNotFound {
                return word
            }
        }

        for language in languages {
            checker.setLanguage(language)
            guard let guesses = checker.guesses(
                forWordRange: range,
                in: core,
                language: language,
                inSpellDocumentWithTag: tag
            ) else { continue }

            let folded = core.foldingForMatch()
            for guess in guesses {
                let candidate = guess.strippingEdgePunctuation()
                guard candidate.count >= 4 else { continue }
                let distance = levenshtein(folded, candidate.foldingForMatch())
                let longest = max(folded.count, candidate.count)
                guard distance > 0, distance <= 2, Double(distance) / Double(longest) <= 0.34 else {
                    continue
                }
                return word.replacingOccurrences(of: core, with: spelled(candidate, like: core))
            }
        }
        return word
    }

    private static func spelled(_ replacement: String, like original: String) -> String {
        if original.first?.isUppercase == true {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}

/// Diff a pasted transcript against the field the user then edited. Only close
/// 1-for-1 word substitutions become dictionary entries — rewrites and brand-new
/// words are ignored.
enum CorrectionLearner {
    static func extract(
        original: String,
        edited: String,
        dictionary: [String]
    ) -> [String] {
        guard !original.isEmpty, !edited.isEmpty, original != edited else { return [] }

        let region = editedRegion(original: original, field: edited)
        if region == original { return [] }

        let origWords = tokenize(original)
        let editedWords = tokenize(region)
        guard !origWords.isEmpty, !editedWords.isEmpty else { return [] }

        let substitutions = substitutions(from: origWords, to: editedWords)
        if origWords.count >= 4,
           Double(substitutions.count) > Double(origWords.count) * 0.5 {
            return []
        }

        let known = Set(dictionary.map { $0.foldingForMatch() })
        var seen = Set<String>()
        var learned: [String] = []

        for (from, to) in substitutions {
            let folded = to.foldingForMatch()
            if known.contains(folded) || seen.contains(folded) { continue }
            if from.foldingForMatch() == folded { continue }
            if to.count < 3 { continue }

            let distance = levenshtein(from.foldingForMatch(), folded)
            let longest = max(from.count, to.count)
            guard longest > 0, Double(distance) / Double(longest) <= 0.65 else { continue }

            learned.append(to)
            seen.insert(folded)
        }
        return learned
    }

    static func mentionsPaste(original: String, field: String) -> Bool {
        guard !original.isEmpty, !field.isEmpty else { return false }
        if field.contains(original) { return true }

        let origWords = tokenize(original)
        let fieldWords = tokenize(field)
        guard !origWords.isEmpty else { return false }
        if fieldWords.count <= origWords.count {
            return overlap(origWords, fieldWords) >= max(1, Int(ceil(Double(origWords.count) * 0.3)))
        }
        return windowOverlap(original: origWords, field: fieldWords) >= max(1, Int(ceil(Double(origWords.count) * 0.3)))
    }

    private static func editedRegion(original: String, field: String) -> String {
        if field.count <= Int(Double(original.count) * 1.5) {
            return field
        }
        if field.contains(original) {
            return original
        }

        let origWords = tokenize(original)
        let fieldWords = tokenize(field)
        let window = origWords.count
        guard window > 0, fieldWords.count > window else { return field }

        var bestStart = 0
        var bestScore = -1
        for start in 0...(fieldWords.count - window) {
            var matches = 0
            for offset in 0..<window where fieldWords[start + offset].caseInsensitiveCompare(origWords[offset]) == .orderedSame {
                matches += 1
            }
            if matches > bestScore {
                bestScore = matches
                bestStart = start
            }
        }
        if bestScore < Int(ceil(Double(window) * 0.3)) {
            return field
        }
        return fieldWords[bestStart..<(bestStart + window)].joined(separator: " ")
    }

    private static func substitutions(from origWords: [String], to editedWords: [String]) -> [(String, String)] {
        let rows = origWords.count
        let cols = editedWords.count
        var table = Array(repeating: Array(repeating: 0, count: cols + 1), count: rows + 1)
        for i in 1...rows {
            for j in 1...cols {
                if origWords[i - 1].caseInsensitiveCompare(editedWords[j - 1]) == .orderedSame {
                    table[i][j] = table[i - 1][j - 1] + 1
                } else {
                    table[i][j] = max(table[i - 1][j], table[i][j - 1])
                }
            }
        }

        var aligned: [(String?, String?)] = []
        var i = rows
        var j = cols
        while i > 0 || j > 0 {
            if i > 0, j > 0, origWords[i - 1].caseInsensitiveCompare(editedWords[j - 1]) == .orderedSame {
                aligned.insert((origWords[i - 1], editedWords[j - 1]), at: 0)
                i -= 1
                j -= 1
            } else if j > 0, i == 0 || table[i][j - 1] >= table[i - 1][j] {
                aligned.insert((nil, editedWords[j - 1]), at: 0)
                j -= 1
            } else {
                aligned.insert((origWords[i - 1], nil), at: 0)
                i -= 1
            }
        }

        var pairs: [(String, String)] = []
        var index = 0
        while index + 1 < aligned.count {
            if let from = aligned[index].0, aligned[index].1 == nil,
               aligned[index + 1].0 == nil, let to = aligned[index + 1].1 {
                pairs.append((from, to))
                index += 2
            } else {
                index += 1
            }
        }
        return pairs
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace })
            .map { String($0).strippingEdgePunctuation() }
            .filter { !$0.isEmpty }
    }

    private static func overlap(_ left: [String], _ right: [String]) -> Int {
        let window = min(left.count, right.count)
        var matches = 0
        for index in 0..<window where left[index].caseInsensitiveCompare(right[index]) == .orderedSame {
            matches += 1
        }
        return matches
    }

    private static func windowOverlap(original: [String], field: [String]) -> Int {
        let window = original.count
        var best = 0
        for start in 0...(field.count - window) {
            var matches = 0
            for offset in 0..<window where field[start + offset].caseInsensitiveCompare(original[offset]) == .orderedSame {
                matches += 1
            }
            best = max(best, matches)
        }
        return best
    }
}

private extension String {
    var matchKey: String {
        foldingForMatch().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    var punctuationPrefix: String {
        String(prefix { !$0.isLetter && !$0.isNumber })
    }

    var punctuationSuffix: String {
        guard let last = lastIndex(where: { $0.isLetter || $0.isNumber }) else { return self }
        return String(self[index(after: last)...])
    }

    var isFuzzyKey: Bool {
        !isEmpty && allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    var isSoundexKey: Bool {
        !isEmpty && allSatisfy { $0.isASCII && $0.isLetter }
    }

    func foldingForMatch() -> String {
        folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    func strippingEdgePunctuation() -> String {
        trimmingCharacters(in: CharacterSet.letters.union(.decimalDigits).inverted)
    }
}

private func levenshtein(_ left: String, _ right: String) -> Int {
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
            current[j] = min(
                previous[j] + 1,
                current[j - 1] + 1,
                previous[j - 1] + cost
            )
        }
        swap(&previous, &current)
    }
    return previous[b.count]
}

private func soundex(_ text: String) -> String {
    let letters = text.uppercased().filter { $0.isASCII && $0.isLetter }
    guard let first = letters.first else { return "" }

    func mapped(_ character: Character) -> Character? {
        switch character {
        case "B", "F", "P", "V": return "1"
        case "C", "G", "J", "K", "Q", "S", "X", "Z": return "2"
        case "D", "T": return "3"
        case "L": return "4"
        case "M", "N": return "5"
        case "R": return "6"
        default: return nil
        }
    }

    var result = String(first)
    var previous = mapped(first)
    for character in letters.dropFirst() {
        guard let code = mapped(character) else {
            if character != "H", character != "W" {
                previous = nil
            }
            continue
        }
        if code != previous {
            result.append(code)
            previous = code
        }
        if result.count == 4 { break }
    }
    while result.count < 4 {
        result.append("0")
    }
    return String(result.prefix(4))
}
