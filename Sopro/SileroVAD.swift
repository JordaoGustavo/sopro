import CoreML
import Foundation

/// Silero VAD v6 on Core ML (FluidAudio's MIT conversion of snakers4/silero-vad), the neural
/// speech detector Perssua runs through whisper.cpp. Same gate as Perssua: a cheap RMS check,
/// then the model at 0.5. The model judges sound, not loudness, so fans, typing and music
/// stop counting as speech and quiet voices stop being dropped.
final class SileroVAD: @unchecked Sendable {
    static let shared = SileroVAD(modelURL: Bundle.main.url(forResource: "SileroVAD", withExtension: "mlmodelc"))

    static let chunkSamples = 512
    static let contextSamples = 64
    static let stateSize = 128
    /// Speech starts at 0.5 and only ends below 0.35, so short dips between words don't flicker.
    static let speechThreshold: Float = 0.5
    static let silenceThreshold: Float = 0.35
    /// Perssua's first stage: below this RMS a slice is silence without asking the model.
    static let rmsFloor: Float = 0.0015

    private let model: MLModel?
    private let lock = NSLock()

    /// Recordings grow while fn is held and are re-checked every ~200 ms;
    /// keep the scored prefix and its LSTM state so only the new audio is run.
    private var cachedCount = 0
    private var cachedProbabilities: [Float] = []
    private var cachedProbe: [Float] = []
    private var cachedTail: [Float] = []
    private var hidden: MLMultiArray?
    private var cell: MLMultiArray?
    private var context: [Float] = []

    init(modelURL: URL?) {
        guard let modelURL else {
            model = nil
            return
        }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        model = try? MLModel(contentsOf: modelURL, configuration: config)
    }

    var isAvailable: Bool { model != nil }

    /// Speech probability per 512-sample slice (32 ms at 16 kHz), or nil if the model is missing.
    func probabilities(_ samples: [Float]) -> [Float]? {
        guard let model else { return nil }
        lock.lock(); defer { lock.unlock() }

        if !continues(samples) {
            resetState()
        }
        var start = cachedCount
        while start + Self.chunkSamples <= samples.count {
            let end = start + Self.chunkSamples
            let slice = Array(samples[start..<end])
            let probability: Float
            if rms(slice) < Self.rmsFloor {
                probability = 0
            } else {
                guard let scored = predict(model, slice) else {
                    resetState()
                    return nil
                }
                probability = scored
            }
            cachedProbabilities.append(probability)
            context = Array(slice.suffix(Self.contextSamples))
            start = end
        }
        cachedCount = start
        cachedProbe = Array(samples.prefix(256))
        cachedTail = Array(samples[..<start].suffix(Self.chunkSamples))
        return cachedProbabilities
    }

    /// Voiced / silent per `frameSamples` frame, with Silero's start/end hysteresis.
    func voicedFrames(_ samples: [Float], frameSamples: Int) -> [Bool]? {
        guard frameSamples > 0, let probabilities = probabilities(samples) else { return nil }
        var speaking = false
        let chunks = probabilities.map { probability -> Bool in
            if speaking {
                speaking = probability >= Self.silenceThreshold
            } else {
                speaking = probability >= Self.speechThreshold
            }
            return speaking
        }
        let frameCount = samples.count / frameSamples
        return (0..<frameCount).map { frame in
            let center = frame * frameSamples + frameSamples / 2
            let chunk = center / Self.chunkSamples
            return chunk < chunks.count ? chunks[chunk] : (chunks.last ?? false)
        }
    }

    private func continues(_ samples: [Float]) -> Bool {
        guard cachedCount > 0, samples.count >= cachedCount else { return false }
        return Array(samples.prefix(cachedProbe.count)) == cachedProbe
            && Array(samples[..<cachedCount].suffix(cachedTail.count)) == cachedTail
    }

    private func resetState() {
        cachedCount = 0
        cachedProbabilities = []
        cachedProbe = []
        cachedTail = []
        hidden = Self.zeros(Self.stateSize)
        cell = Self.zeros(Self.stateSize)
        context = [Float](repeating: 0, count: Self.contextSamples)
    }

    private func predict(_ model: MLModel, _ slice: [Float]) -> Float? {
        guard let hidden, let cell,
              let input = try? MLMultiArray(
                shape: [1, NSNumber(value: Self.contextSamples + Self.chunkSamples)],
                dataType: .float32
              )
        else { return nil }
        let window = context + slice
        let pointer = input.dataPointer.bindMemory(to: Float.self, capacity: window.count)
        for (index, value) in window.enumerated() {
            pointer[index] = value
        }
        let features: [String: Any] = [
            "audio_input": input,
            "hidden_state": hidden,
            "cell_state": cell
        ]
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: features),
              let output = try? model.prediction(from: provider),
              let probability = output.featureValue(for: "vad_output")?.multiArrayValue?[0].floatValue,
              let nextHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
              let nextCell = output.featureValue(for: "new_cell_state")?.multiArrayValue
        else { return nil }
        self.hidden = nextHidden
        self.cell = nextCell
        return probability
    }

    private func rms(_ slice: [Float]) -> Float {
        var sum: Float = 0
        for sample in slice { sum += sample * sample }
        return sqrt(sum / Float(max(1, slice.count)))
    }

    private static func zeros(_ count: Int) -> MLMultiArray? {
        guard let array = try? MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32) else {
            return nil
        }
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: count)
        for index in 0..<count { pointer[index] = 0 }
        return array
    }
}
