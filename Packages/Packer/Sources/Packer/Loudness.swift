import AVFoundation
import Core

/// Интегральная громкость по ITU-R BS.1770-4 / EBU R128 для 48 кГц плюс пик по сэмплам.
/// Моно считается как dual-mono (вес ×2): слушаем в оба уха.
public final class LoudnessMeter {
    struct Biquad {
        let b0, b1, b2, a1, a2: Double
        var z1 = 0.0
        var z2 = 0.0

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        /// Ступень 1 K-фильтра: полка высоких частот (коэффициенты BS.1770-4 для 48 кГц).
        static func shelf() -> Biquad {
            Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                   a1: -1.69065929318241, a2: 0.73248077421585)
        }

        /// Ступень 2 K-фильтра: срез низких частот (RLB).
        static func highPass() -> Biquad {
            Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
        }
    }

    /// 100 мс при 48 кГц. Блок 400 мс = 4 шага, перекрытие 75 %.
    private static let stepFrames = 4_800

    private var channels = 0
    private var shelf: [Biquad] = []
    private var highPass: [Biquad] = []
    private var stepSum = 0.0
    private var stepFill = 0
    /// Средний квадрат каждого 100-мс шага, сумма по каналам с весом.
    private var steps: [Double] = []
    private var peak: Float = 0

    public init() {}

    public func feed(_ buffer: AVAudioPCMBuffer) {
        precondition(buffer.format.sampleRate == 48_000, "LoudnessMeter ждёт 48 кГц (см. PCM48)")
        precondition(buffer.format.commonFormat == .pcmFormatFloat32 && buffer.floatChannelData != nil,
                     "LoudnessMeter ждёт float32 (см. PCM48)")
        let data = buffer.floatChannelData!
        let count = Int(buffer.format.channelCount)
        if channels == 0 {
            channels = count
            shelf = Array(repeating: .shelf(), count: count)
            highPass = Array(repeating: .highPass(), count: count)
        }
        precondition(count == channels, "число каналов сменилось посреди трека")
        let weight = channels == 1 ? 2.0 : 1.0
        let frameCount = Int(buffer.frameLength)
        var offset = 0
        while offset < frameCount {
            // Держим фильтры в локальных переменных до конца участка 100-мс шага.
            let span = min(Self.stepFrames - stepFill, frameCount - offset)
            var energy = 0.0
            var maxPeak = peak
            for channel in 0..<channels {
                let samples = data[channel]
                var shelfFilter = shelf[channel]
                var passFilter = highPass[channel]
                var channelEnergy = 0.0
                for index in offset..<(offset + span) {
                    let sample = samples[index]
                    maxPeak = max(maxPeak, abs(sample))
                    let filtered = passFilter.process(shelfFilter.process(Double(sample)))
                    channelEnergy += filtered * filtered
                }
                shelf[channel] = shelfFilter
                highPass[channel] = passFilter
                energy += channelEnergy
            }
            peak = maxPeak
            stepSum += energy * weight
            stepFill += span
            offset += span
            if stepFill == Self.stepFrames {
                steps.append(stepSum / Double(Self.stepFrames))
                stepSum = 0
                stepFill = 0
            }
        }
    }

    /// Интегральная громкость, LUFS: абсолютный гейт −70 LUFS, затем относительный −10 LU.
    public var integratedLUFS: Double? {
        guard steps.count >= 4 else { return nil }
        let blocks = (3..<steps.count).map { (steps[$0 - 3] + steps[$0 - 2] + steps[$0 - 1] + steps[$0]) / 4 }
        func loudness(_ z: Double) -> Double { -0.691 + 10 * log10(z) }
        let aboveAbsolute = blocks.filter { $0 > 0 && loudness($0) > -70 }
        guard !aboveAbsolute.isEmpty else { return nil }
        let relativeGate = loudness(aboveAbsolute.reduce(0, +) / Double(aboveAbsolute.count)) - 10
        let gated = aboveAbsolute.filter { loudness($0) > relativeGate }
        return loudness(gated.reduce(0, +) / Double(gated.count))
    }

    /// Пик по сэмплам, dBFS; тишина → −120.
    public var peakDBFS: Double {
        peak > 0 ? max(-120, 20 * log10(Double(peak))) : -120
    }

    /// Только ослабление: gain = min(0, −14 − I).
    public static func gainDB(integratedLUFS: Double) -> Double {
        min(0, QualityLadder.loudnessTargetLUFS - integratedLUFS)
    }
}
