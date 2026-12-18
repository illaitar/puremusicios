import AVFoundation
import Testing
@testable import Packer

/// Подать синус 1 кГц заданного уровня, кусками по 1 с.
private func feedSine(_ meter: LoudnessMeter, channels: Int, dbfs: Double, seconds: Double, phase: inout Double) {
    var left = Int(seconds * 48_000)
    while left > 0 {
        let n = min(left, 48_000)
        let s = DiagnosticSignals.sine(frequency: 1_000, amplitudeDBFS: dbfs, frames: n, phase: &phase)
        meter.feed(DiagnosticSignals.buffer(Array(repeating: s, count: channels)))
        left -= n
    }
}

/// Тесты из EBU Tech 3341 (стерео, синус 1 кГц).
struct LoudnessTests {
    @Test func tech3341Case1() throws {
        let m = LoudnessMeter()
        var p = 0.0
        feedSine(m, channels: 2, dbfs: -23, seconds: 20, phase: &p)
        let lufs = try #require(m.integratedLUFS)
        #expect(abs(lufs - -23.0) <= 0.1)
    }

    @Test func tech3341Case2() throws {
        let m = LoudnessMeter()
        var p = 0.0
        feedSine(m, channels: 2, dbfs: -33, seconds: 20, phase: &p)
        let lufs = try #require(m.integratedLUFS)
        #expect(abs(lufs - -33.0) <= 0.1)
    }

    @Test func tech3341Case3RelativeGate() throws {
        let m = LoudnessMeter()
        var p = 0.0
        feedSine(m, channels: 2, dbfs: -36, seconds: 10, phase: &p)
        feedSine(m, channels: 2, dbfs: -23, seconds: 60, phase: &p)
        feedSine(m, channels: 2, dbfs: -36, seconds: 10, phase: &p)
        let lufs = try #require(m.integratedLUFS)
        #expect(abs(lufs - -23.0) <= 0.1)
    }

    @Test func tech3341Case4AbsoluteGate() throws {
        let m = LoudnessMeter()
        var p = 0.0
        for (dbfs, seconds) in [(-72.0, 10.0), (-36, 10), (-23, 60), (-36, 10), (-72, 10)] {
            feedSine(m, channels: 2, dbfs: dbfs, seconds: seconds, phase: &p)
        }
        let lufs = try #require(m.integratedLUFS)
        #expect(abs(lufs - -23.0) <= 0.1)
    }

    @Test func monoCountsAsDualMono() throws {
        let m = LoudnessMeter()
        var p = 0.0
        feedSine(m, channels: 1, dbfs: -23, seconds: 20, phase: &p)
        let lufs = try #require(m.integratedLUFS)
        #expect(abs(lufs - -23.0) <= 0.1)
    }

    @Test func silenceAndShortInputHaveNoLoudness() {
        let silent = LoudnessMeter()
        silent.feed(DiagnosticSignals.buffer([[Float](repeating: 0, count: 240_000), [Float](repeating: 0, count: 240_000)]))
        #expect(silent.integratedLUFS == nil)
        #expect(silent.peakDBFS == -120)

        let short = LoudnessMeter()
        var p = 0.0
        feedSine(short, channels: 2, dbfs: -20, seconds: 0.3, phase: &p)
        #expect(short.integratedLUFS == nil)
    }

    @Test func samplePeak() {
        let m = LoudnessMeter()
        var p = 0.0
        feedSine(m, channels: 2, dbfs: -6, seconds: 1, phase: &p)
        #expect(abs(m.peakDBFS - -6.0) <= 0.01)
    }

    @Test(arguments: [1, 2])
    func unevenBuffersPreserveLoudnessAndPeak(channelCount: Int) throws {
        let frameCount = 53_071
        var leftPhase = 0.0
        var rightPhase = 0.0
        let left = DiagnosticSignals.sine(frequency: 173, amplitudeDBFS: -16, frames: frameCount, phase: &leftPhase)
        let right = DiagnosticSignals.sine(frequency: 1_371, amplitudeDBFS: -8, frames: frameCount, phase: &rightPhase)
        let channels = channelCount == 1 ? [left] : [left, right]
        let whole = LoudnessMeter()
        whole.feed(DiagnosticSignals.buffer(channels))

        let split = LoudnessMeter()
        var offset = 0
        for size in [4_799, 2, 19_347, 11_104, 17_819] {
            let range = offset..<(offset + size)
            split.feed(DiagnosticSignals.buffer(channels.map { Array($0[range]) }))
            offset += size
        }

        let wholeLUFS = try #require(whole.integratedLUFS)
        let splitLUFS = try #require(split.integratedLUFS)
        #expect(abs(splitLUFS - wholeLUFS) < 1e-9)
        #expect(split.peakDBFS == whole.peakDBFS)
        #expect(abs(split.peakDBFS - (channelCount == 1 ? -16 : -8)) < 0.001)
    }

    @Test func gainOnlyAttenuates() {
        // §5 Example A: I = −8,9 → −5,1 дБ → громкость 0,556.
        #expect(abs(LoudnessMeter.gainDB(integratedLUFS: -8.9) - -5.1) < 1e-9)
        #expect(abs(pow(10, LoudnessMeter.gainDB(integratedLUFS: -8.9) / 20) - 0.556) <= 0.001)
        // §6: тихий трек не усиливаем.
        #expect(LoudnessMeter.gainDB(integratedLUFS: -19) == 0)
        #expect(LoudnessMeter.gainDB(integratedLUFS: -14) == 0)
    }
}
