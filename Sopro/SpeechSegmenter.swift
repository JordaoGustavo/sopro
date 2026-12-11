import Foundation

enum SpeechSegmenter {
    struct Chunk {
        let start: Int
        let end: Int
    }

    static func chunks(
        in samples: [Float],
        sampleRate: Double = AudioCapture.sampleRate,
        maxChunkSeconds: Double = 12
    ) -> [Chunk] {
        let frame = max(1, Int(sampleRate * 0.02))
        let minVoice = Int(sampleRate * 0.16)
        let splitSilence = Int(sampleRate * 1.0)
        let maxChunk = Int(sampleRate * maxChunkSeconds)
        let overlap = Int(sampleRate * TranscriptionPolicy.bilingualOverlapSeconds)

        let voiced = VoiceActivity.voicedFrames(samples, sampleRate: sampleRate)

        var raw: [(Int, Int)] = []
        var index = 0
        while index < voiced.count {
            while index < voiced.count, !voiced[index] { index += 1 }
            guard index < voiced.count else { break }
            let startFrame = index
            while index < voiced.count, voiced[index] { index += 1 }
            let start = startFrame * frame
            let end = min(samples.count, index * frame)
            if end - start >= minVoice {
                raw.append((start, end))
            }
        }

        if raw.isEmpty {
            return []
        }

        var merged: [(Int, Int)] = [raw[0]]
        for region in raw.dropFirst() {
            let last = merged.count - 1
            if region.0 - merged[last].1 < splitSilence {
                merged[last] = (merged[last].0, region.1)
            } else {
                merged.append(region)
            }
        }

        var result: [Chunk] = []
        for region in merged {
            var cursor = region.0
            while region.1 - cursor > maxChunk {
                let limit = min(region.1, cursor + maxChunk)
                let searchStart = max(cursor + Int(sampleRate * 1.1), limit - Int(sampleRate * 3))
                let cut = valley(
                    in: samples,
                    start: searchStart,
                    end: limit,
                    fallback: limit
                )
                if cut - cursor < minVoice { break }
                result.append(Chunk(start: cursor, end: cut))
                let stepped = cut - overlap
                cursor = stepped > cursor ? stepped : cut
            }
            if region.1 - cursor >= minVoice {
                result.append(Chunk(start: cursor, end: region.1))
            }
        }
        return result
    }

    /// Widens chunks so together they cover every sample: cuts move to the middle of each
    /// pause and the outer chunks reach the ends. A soft word in a pause ("or", "okay")
    /// is often below the speech detector, and a gap between chunks silently deletes it.
    static func covering(_ chunks: [Chunk], total: Int) -> [Chunk] {
        guard !chunks.isEmpty else { return [] }
        return chunks.indices.map { index in
            let chunk = chunks[index]
            var start = chunk.start
            var end = chunk.end
            if index == 0 {
                start = 0
            } else if chunks[index - 1].end < chunk.start {
                start = (chunks[index - 1].end + chunk.start) / 2
            }
            if index == chunks.count - 1 {
                end = total
            } else if chunk.end < chunks[index + 1].start {
                end = (chunk.end + chunks[index + 1].start) / 2
            }
            return Chunk(start: start, end: end)
        }
    }

    static func voicedSpan(
        in samples: [Float],
        sampleRate: Double = AudioCapture.sampleRate,
        padding: Double = 0.4,
        trailingPadding: Double = 0.8
    ) -> Range<Int>? {
        let regions = chunks(in: samples, sampleRate: sampleRate)
        guard let first = regions.first, let last = regions.last else { return nil }
        let lead = Int(sampleRate * padding)
        let trail = Int(sampleRate * trailingPadding)
        let start = max(0, first.start - lead)
        let end = min(samples.count, last.end + trail)
        guard end > start else { return nil }
        return start..<end
    }

    private static func valley(in samples: [Float], start: Int, end: Int, fallback: Int) -> Int {
        guard end - start > 64 else { return fallback }
        let window = 160
        var best = fallback
        var bestEnergy = Float.greatestFiniteMagnitude
        var i = start
        while i + window < end {
            var sum: Float = 0
            let limit = i + window
            var j = i
            while j < limit {
                let sample = samples[j]
                sum += sample * sample
                j += 1
            }
            if sum < bestEnergy {
                bestEnergy = sum
                best = i + window / 2
            }
            i += window
        }
        return best
    }
}

enum TranscriptionInput {
    static func slice(
        from samples: [Float],
        sampleRate: Double = AudioCapture.sampleRate
    ) -> [Float] {
        guard let span = SpeechSegmenter.voicedSpan(in: samples, sampleRate: sampleRate) else {
            return []
        }
        return Array(samples[span])
    }
}
