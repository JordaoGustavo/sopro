import AVFoundation
import Foundation

/// End-to-end: real and synthetic recordings → Sopro's Whisper path (Silero, chunking,
/// language choice, filters) → compared with what was actually said.
@main
struct RunE2E {
    struct Case: Decodable {
        let name: String
        let languages: [String]
        let expected: String
        let mustContain: [String]
        let maxWER: Double
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let only = CommandLine.arguments.dropFirst(2).first
        let cases = try JSONDecoder().decode(
            [Case].self,
            from: Data(contentsOf: root.appendingPathComponent("SoproTests/E2E/cases.json"))
        ).filter { only == nil || $0.name.contains(only!) }

        VoiceActivity.neural = SileroVAD(
            modelURL: root.appendingPathComponent("Sopro/Resources/SileroVAD.mlmodelc")
        )
        let engine = WhisperService()
        try await engine.load(model: .turbo, languages: [.english, .portuguese]) { _, _ in }

        var failed = 0
        for item in cases {
            let audio = try readWav(root.appendingPathComponent("SoproTests/E2E/cases/\(item.name).wav"))
            let languages = Set(item.languages.compactMap(SpokenLanguage.init(rawValue:)))
            let started = Date()
            let result = try await engine.transcribe(samples: audio, languages: languages, dictionary: [])
            let text = TranscriptCleaner.clean(result.text)
            let seconds = Date().timeIntervalSince(started)

            let wer = wordErrorRate(expected: item.expected, actual: text)
            let missing = item.mustContain.filter { !normalize(text).contains(normalize($0)) }
            let pass = wer <= item.maxWER && missing.isEmpty
            if !pass { failed += 1 }

            print("\(pass ? "PASS" : "FAIL")  \(item.name)  WER \(percent(wer)) (max \(percent(item.maxWER)))  \(String(format: "%.1f", seconds)) s  [\(result.language ?? "-")]")
            if !pass {
                print("      expected: \(item.expected)")
                print("      got:      \(text)")
                if !missing.isEmpty { print("      missing:  \(missing.joined(separator: " | "))") }
            }
        }
        print(failed == 0 ? "OK (\(cases.count) cases)" : "FAILED \(failed) of \(cases.count)")
        exit(failed == 0 ? 0 : 1)
    }

    static func readWav(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            return []
        }
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive], locale: nil)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// Word-level edit distance over the expected length; punctuation and case ignored.
    static func wordErrorRate(expected: String, actual: String) -> Double {
        let reference = normalize(expected).split(separator: " ")
        let hypothesis = normalize(actual).split(separator: " ")
        guard !reference.isEmpty else { return hypothesis.isEmpty ? 0 : 1 }
        var previous = Array(0...hypothesis.count)
        for (i, word) in reference.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: hypothesis.count)
            for (j, other) in hypothesis.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (word == other ? 0 : 1))
            }
            previous = current
        }
        return Double(previous[hypothesis.count]) / Double(reference.count)
    }

    static func percent(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }
}
