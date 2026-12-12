import Foundation
import VoiceDraftCore

enum HotkeySpikeCommand {
    struct Report: Encodable {
        let scenario: String
        let sampleRate: Int
        let vadMinRMS: Float
        let shortUtterance180msPassed: Bool
        let shortUtterance300msPassed: Bool
        let silenceRejected: Bool
        let pass: Bool
    }

    static func run() -> Int32 {
        let short180 = makeTonePCM16LE(durationMs: 180, amplitude: 0.15)
        let short300 = makeTonePCM16LE(durationMs: 300, amplitude: 0.12)
        let silence = Data(count: 16_000 * 2 / 4) // 250ms silence

        let vad180 = AudioRMSMetrics.detectSpeech(in: short180)
        let vad300 = AudioRMSMetrics.detectSpeech(in: short300)
        let silenceDetected = AudioRMSMetrics.detectSpeech(in: silence)

        let pass = vad180 && vad300 && !silenceDetected
        let report = Report(
            scenario: "EXP-02-VAD-ShortUtterance",
            sampleRate: 16_000,
            vadMinRMS: AudioRMSMetrics.minimumSpeechRMS,
            shortUtterance180msPassed: vad180,
            shortUtterance300msPassed: vad300,
            silenceRejected: !silenceDetected,
            pass: pass
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let json = try? encoder.encode(report) {
            print(String(decoding: json, as: UTF8.self))
        }
        return pass ? 0 : 1
    }

    private static func makeTonePCM16LE(durationMs: Int, amplitude: Float) -> Data {
        let count = (16_000 * durationMs) / 1000
        var data = Data(count: count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let sample = sin(Double(i) * 2.0 * .pi * 220.0 / 16_000.0) * Double(amplitude)
                let intSample = Int16((sample * 32767.0).rounded())
                let bits = UInt16(bitPattern: intSample)
                out[i * 2] = UInt8(bits & 0x00FF)
                out[i * 2 + 1] = UInt8((bits >> 8) & 0x00FF)
            }
        }
        return data
    }
}
