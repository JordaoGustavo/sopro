import AVFoundation
import Foundation

final class AudioCapture: @unchecked Sendable {
    static let sampleRate: Double = 16_000

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var startedAt: Date?
    /// Time from start() to the first audio buffer; words spoken before it are lost.
    private(set) var firstAudioDelay: TimeInterval?
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    private var tapInstalled = false

    var onLevel: ((Float, [Float]) -> Void)?

    func start() throws {
        stop()
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        startedAt = Date()
        firstAudioDelay = nil
        lock.unlock()

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInput
        }

        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false
        )!

        let needsConvert =
            abs(inputFormat.sampleRate - Self.sampleRate) > 1
            || inputFormat.channelCount != 1
            || inputFormat.commonFormat != .pcmFormatFloat32
        converter = needsConvert ? AVAudioConverter(from: inputFormat, to: targetFormat) : nil

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.ingest(buffer, targetFormat: targetFormat)
        }
        tapInstalled = true
        try engine.start()
    }

    func stop() -> [Float] {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        converter = nil
        lock.lock()
        let copy = samples
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        return copy
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    private func ingest(_ buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        let converted: AVAudioPCMBuffer
        if let converter {
            let ratio = targetFormat.sampleRate / buffer.format.sampleRate
            let frames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 2
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frames) else { return }
            output.frameLength = output.frameCapacity
            var error: NSError?
            var consumed = false
            converter.convert(to: output, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            if error != nil { return }
            converted = output
        } else {
            converted = buffer
        }

        guard let channel = converted.floatChannelData?[0] else { return }
        let count = Int(converted.frameLength)
        var chunk = [Float](repeating: 0, count: count)
        memcpy(&chunk, channel, count * MemoryLayout<Float>.size)

        lock.lock()
        if firstAudioDelay == nil, let startedAt {
            firstAudioDelay = Date().timeIntervalSince(startedAt)
        }
        samples.append(contentsOf: chunk)
        lock.unlock()

        var sum: Float = 0
        for sample in chunk {
            sum += sample * sample
        }
        let rms = count > 0 ? sqrt(sum / Float(count)) : 0
        let level = min(1, rms * 8)

        let downsampled = downsample(chunk, bins: 48)
        DispatchQueue.main.async { [weak self] in
            self?.onLevel?(level, downsampled)
        }
    }

    private func downsample(_ data: [Float], bins: Int) -> [Float] {
        guard !data.isEmpty else { return Array(repeating: 0, count: bins) }
        let window = max(1, data.count / bins)
        var result = [Float](repeating: 0, count: bins)
        for i in 0..<bins {
            let start = i * window
            let end = min(data.count, start + window)
            if start >= end { break }
            var peak: Float = 0
            for sample in data[start..<end] {
                peak = max(peak, abs(sample))
            }
            result[i] = min(1, peak * 4)
        }
        return result
    }

    enum CaptureError: LocalizedError {
        case noInput

        var errorDescription: String? {
            "Nenhum microfone disponível."
        }
    }
}
