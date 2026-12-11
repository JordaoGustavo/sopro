import Foundation

/// Frame-level speech detection with a threshold that follows the room.
/// A fixed RMS cut lets fans and music through and drops quiet speakers; this one
/// measures the noise floor of the recording and asks speech to stand above it.
enum VoiceActivity {
    static let frameSeconds = 0.02
    /// The old fixed cut, kept for signals with no quiet part to measure.
    static let baselineThreshold: Float = 0.006
    static let minThreshold: Float = 0.0035
    static let maxThreshold: Float = 0.05
    static let floorMultiplier: Float = 3

    static func frameRMS(_ samples: [Float], sampleRate: Double = AudioCapture.sampleRate) -> [Float] {
        let frame = max(1, Int(sampleRate * frameSeconds))
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / frame)
        var i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            var j = i
            let end = i + frame
            while j < end {
                let sample = samples[j]
                sum += sample * sample
                j += 1
            }
            levels.append(sqrt(sum / Float(frame)))
            i += frame
        }
        return levels
    }

    static func threshold(for levels: [Float]) -> Float {
        guard levels.count >= 25 else { return baselineThreshold }
        let sorted = levels.sorted()
        let floor = sorted[sorted.count / 10]
        let loud = sorted[sorted.count * 9 / 10]
        let adaptive = floor * floorMultiplier
        // No dynamic range means no pause to learn the room from (or one long note): stay put.
        guard loud >= adaptive else { return baselineThreshold }
        return min(maxThreshold, max(minThreshold, adaptive))
    }

    /// Silero when its model loaded; the adaptive energy cut otherwise.
    static var neural: SileroVAD? = SileroVAD.shared.isAvailable ? SileroVAD.shared : nil

    /// Speech when Silero *or* the adaptive energy cut hears it. Silero's LSTM needs ~0.5 s
    /// to warm up, so it scores the first word of a dictation low even when it is loud
    /// (measured: "Olá" at RMS 0.25 scored 0.06–0.15). The energy cut already ignores
    /// steady noise, so the union keeps first words without letting fans back in.
    static func voicedFrames(_ samples: [Float], sampleRate: Double = AudioCapture.sampleRate) -> [Bool] {
        let frame = max(1, Int(sampleRate * frameSeconds))
        let energy = energyFrames(samples, sampleRate: sampleRate)
        guard sampleRate == 16_000, let neural = neural?.voicedFrames(samples, frameSamples: frame) else {
            return energy
        }
        return energy.indices.map { energy[$0] || ($0 < neural.count && neural[$0]) }
    }

    static func energyFrames(_ samples: [Float], sampleRate: Double = AudioCapture.sampleRate) -> [Bool] {
        let levels = frameRMS(samples, sampleRate: sampleRate)
        let cut = threshold(for: levels)
        return levels.map { $0 >= cut }
    }
}
