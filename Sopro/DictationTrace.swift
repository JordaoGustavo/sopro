import Foundation

/// Segments the final pass threw away, so a cut sentence can be traced to its cause.
final class DecodeTrace: @unchecked Sendable {
    static let shared = DecodeTrace()

    private let lock = NSLock()
    private var dropped: [String] = []

    func reset() {
        lock.lock(); dropped = []; lock.unlock()
    }

    func noteDropped(_ text: String, avgLogprob: Float) {
        lock.lock()
        dropped.append(String(format: "%@ (logprob %.2f)", text, avgLogprob))
        lock.unlock()
    }

    func take() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let value = dropped
        dropped = []
        return value
    }
}

/// The last dictations, kept on this Mac for diagnosis: the exact audio Whisper got
/// plus what each stage produced. Lives next to the history; only the newest are kept.
enum DictationTrace {
    static let keep = 30

    static var directory: URL {
        DictationHistory.defaultURL.deletingLastPathComponent()
            .appendingPathComponent("traces", isDirectory: true)
    }

    struct Record: Encodable {
        var startedAt: Date
        var engine: String
        var languages: [String]
        var capturedSeconds: Double
        var firstAudioDelayMs: Int?
        var tailGraceMs: Int
        var speechStartSeconds: Double?
        var speechEndSeconds: Double?
        var engineText: String
        var droppedSegments: [String]
        var language: String?
        var final: String
        var decodeMs: Int
        var totalMs: Int
    }

    static func save(_ record: Record, samples: [Float], sampleRate: Double = AudioCapture.sampleRate) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let base = directory.appendingPathComponent(formatter.string(from: record.startedAt))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let json = try? encoder.encode(record) {
            try? json.write(to: base.appendingPathExtension("json"))
        }
        try? wav(samples, sampleRate: sampleRate).write(to: base.appendingPathExtension("wav"))
        prune()
    }

    private static func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let stems = Set(files.map { $0.deletingPathExtension().lastPathComponent }).sorted()
        for stem in stems.dropLast(keep) {
            for ext in ["json", "wav"] {
                try? fm.removeItem(at: directory.appendingPathComponent(stem).appendingPathExtension(ext))
            }
        }
    }

    /// 16-bit PCM mono WAV.
    static func wav(_ samples: [Float], sampleRate: Double) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate)
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        for sample in samples {
            append(Int16(max(-1, min(1, sample)) * Float(Int16.max)))
        }
        return data
    }
}
