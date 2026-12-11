import AppKit
import Foundation

enum PillSound {
    case action
    case pinned

    @MainActor
    static func play(_ cue: PillSound) {
        Player.shared.play(cue)
    }
}

@MainActor
private final class Player {
    static let shared = Player()

    private var current: NSSound?
    private let actionData: Data
    private let pinnedData: Data

    init() {
        actionData = Tone.wav(notes: [(hz: 1046, seconds: 0.07)])
        pinnedData = Tone.wav(notes: [(hz: 698, seconds: 0.055), (hz: 1046, seconds: 0.1)])
    }

    func play(_ cue: PillSound) {
        current?.stop()
        let data = cue == .action ? actionData : pinnedData
        guard let sound = NSSound(data: data) else { return }
        sound.volume = 0.38
        current = sound
        sound.play()
    }
}

private enum Tone {
    static func wav(notes: [(hz: Double, seconds: Double)], gap: Double = 0.025) -> Data {
        let rate = 22_050.0
        var samples: [Int16] = []
        for (index, note) in notes.enumerated() {
            samples += synth(hz: note.hz, seconds: note.seconds, rate: rate)
            if index < notes.count - 1 {
                samples += Array(repeating: 0, count: Int(gap * rate))
            }
        }
        return pcmWav(samples, sampleRate: Int(rate))
    }

    static func synth(hz: Double, seconds: Double, rate: Double) -> [Int16] {
        let count = max(1, Int(seconds * rate))
        var samples = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            let fade = 1 - Double(i) / Double(count)
            let env = exp(-t * 22) * fade
            let value = sin(2 * .pi * hz * t) * env * 0.5
            samples[i] = Int16((max(-1, min(1, value)) * 32_000).rounded())
        }
        return samples
    }

    static func pcmWav(_ samples: [Int16], sampleRate: Int) -> Data {
        let dataSize = samples.count * 2
        var data = Data()
        data.append(ascii("RIFF"))
        data.append(le32(UInt32(36 + dataSize)))
        data.append(ascii("WAVE"))
        data.append(ascii("fmt "))
        data.append(le32(16))
        data.append(le16(1))
        data.append(le16(1))
        data.append(le32(UInt32(sampleRate)))
        data.append(le32(UInt32(sampleRate * 2)))
        data.append(le16(2))
        data.append(le16(16))
        data.append(ascii("data"))
        data.append(le32(UInt32(dataSize)))
        var pcm = samples
        pcm.withUnsafeMutableBytes { data.append(contentsOf: $0) }
        return data
    }

    static func ascii(_ value: String) -> Data {
        Data(value.utf8)
    }

    static func le16(_ value: UInt16) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    static func le32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
