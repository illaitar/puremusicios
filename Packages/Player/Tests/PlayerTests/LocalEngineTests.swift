import AVFoundation
import Foundation
import os
import Testing
import Core
@testable import Player

/// `LocalEngine` напрямую (план 10b): реальный вывод Mac, громкость микшера 0. По одному: выход общий.
@Suite(.serialized, .realOutput, .cleansTemp)
struct LocalEngineTests {
    func item(_ token: UInt64, _ id: String, in paths: StoragePaths) -> LocalEngine.Item {
        LocalEngine.Item(token: token, trackID: id, url: paths.musicDir.appending(path: "\(id).caf"), gainDB: -3,
                         peakDB: EngineFixtures.peakDB)
    }

    /// События до конца очереди (`.finished` без следующего), не дольше seconds (отмена завершает ожидание).
    func collect(_ engine: LocalEngine, seconds: Double = 5) -> Task<[LocalEngine.Event], Never> {
        let task = Task {
            var events: [LocalEngine.Event] = []
            for await e in engine.events {
                events.append(e)
                if case .finished(_, nil) = e { break }
            }
            return events
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            task.cancel()
        }
        return task
    }

    /// Следующие, ещё не прочитанные в плеер, меняются без перезапуска текущего.
    @Test func setUpcomingReplacesUnscheduled() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 1.5, 48_000), ("b", 0.5, 48_000), ("c", 0.5, 48_000)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        let listener = collect(engine)
        let duration = try await engine.play([item(1, "a", in: paths), item(2, "b", in: paths)], from: 0, autoplay: true)
        #expect(abs(duration - 1.5) < 0.001)
        let before = engine.position()
        #expect(before?.token == 1)                                  // play вернулся, когда позиция уже честная
        await engine.setUpcoming(after: 1, [item(3, "c", in: paths)])
        #expect(await engine.plannedTokens == [1, 3])
        let after = engine.position()
        #expect((after?.seconds ?? 0) >= (before?.seconds ?? 0))     // текущий не перезапускался
        let events = await listener.value
        #expect(events == [.finished(token: 1, next: 3), .finished(token: 3, next: nil)])
    }

    /// Пауза держит позицию, перемотка на паузе запоминается, продолжение — сразу с неё.
    @Test func pauseSeekResumeKeepPosition() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 4, 48_000)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        _ = try await engine.play([item(1, "a", in: paths)], from: 0.5, autoplay: true)
        #expect(abs((engine.position()?.seconds ?? 0) - 0.5) < 0.1)
        try await Task.sleep(for: .milliseconds(300))
        await engine.pause()
        let paused = engine.position()?.seconds ?? 0
        #expect(paused > 0.7)
        try await Task.sleep(for: .milliseconds(200))
        #expect(engine.position()?.seconds == paused)
        await engine.seek(to: 2)
        await engine.resume()
        let resumed = engine.position()
        #expect(resumed?.token == 1)
        #expect(abs((resumed?.seconds ?? 0) - 2) < 0.1)
        #expect(abs((resumed?.duration ?? 0) - 4) < 0.001)
        await engine.stop()
    }

    @Test func changesTrackFormatAfterPause() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("stereo", 4, 48_000)])
        let mono = item(2, "mono", in: paths)
        try EngineFixtures.writeTone(mono.url, seconds: 4, rate: 44_100, channels: 1)
        let stereo = item(1, "stereo", in: paths)
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })

        for track in [stereo, mono, stereo] {
            _ = try await engine.play([track], from: 0.5, autoplay: true)
            let position = try #require(engine.position())
            #expect(position.token == track.token)
            #expect(abs(position.seconds - 0.5) < 0.1)
            await engine.pause()
        }
        await engine.stop()
    }

    /// Перемотка на паузе до первого старта считает кадр по частоте файла (44,1 кГц), а не по подключению.
    @Test func seekOnPauseUsesFileRate() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 4, 44_100)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        _ = try await engine.play([item(1, "a", in: paths)], from: 0, autoplay: false)
        await engine.seek(to: 3)
        await engine.resume()
        #expect(abs((engine.position()?.seconds ?? 0) - 3) < 0.05)
        await engine.stop()
    }

    /// Смена конфигурации выхода на паузе (наушники ↔ динамик) не затирает точку, куда перемотали на паузе.
    @Test func configurationChangeOnPauseKeepsSeek() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 4, 48_000)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        _ = try await engine.play([item(1, "a", in: paths)], from: 0.5, autoplay: true)
        await engine.pause()
        await engine.seek(to: 3)
        await engine.configurationChanged()
        await engine.resume()
        #expect(abs((engine.position()?.seconds ?? 0) - 3) < 0.1)
        await engine.stop()
    }

    /// Другая частота у следующего: переподключение на стыке, позиция и длительность — по его файлу.
    @Test func formatChangeReconnectsAtJoin() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 0.4, 48_000), ("b", 0.6, 44_100)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        let listener = collect(engine)
        _ = try await engine.play([item(1, "a", in: paths), item(2, "b", in: paths)], from: 0, autoplay: true)
        let events = await listener.value
        #expect(events == [.finished(token: 1, next: 2), .finished(token: 2, next: nil)])
        let p = engine.position()
        #expect(p?.token == 2)
        #expect(abs((p?.duration ?? 0) - 0.6) < 0.001)
    }

    /// Следующий не открылся: `.failed` с причиной, в плане его нет, игра идёт дальше.
    @Test func missingUpcomingIsReportedAndSkipped() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 0.4, 48_000), ("c", 0.4, 48_000)])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        let listener = collect(engine)
        _ = try await engine.play([item(1, "a", in: paths), item(2, "b", in: paths), item(3, "c", in: paths)],
                                  from: 0, autoplay: true)
        #expect(await engine.plannedTokens == [1, 3])
        let events = await listener.value
        #expect(events == [.failed(token: 2, .missingFile(trackID: "b")),
                           .finished(token: 1, next: 3), .finished(token: 3, next: nil)])
    }

    /// Первый не открылся — ошибка вызывающему, план пуст.
    @Test func missingFirstThrows() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let engine = LocalEngine(processor: nil, outputVolume: 0, log: { _ in })
        await #expect(throws: PlayerError.missingFile(trackID: "x")) {
            _ = try await engine.play([item(1, "x", in: paths)], from: 0, autoplay: true)
        }
        #expect(await engine.plannedTokens.isEmpty)
    }

    /// Контексты обработчика: по одному на элемент, с громкостью и пиком трека (авто-громкость eqfix);
    /// после конца очереди все освобождены.
    @Test func processorContextsAreFreed() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([("a", 0.4, 48_000), ("b", 0.4, 48_000), ("c", 0.4, 48_000)])
        let counts = OSAllocatedUnfairLock(initialState: (made: 0, freed: 0))
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let processor = EngineProcessor(
            process: { _, _, _, _, _, _ in },
            makeContext: { id, gainDB, peakDB, rate, channels in
                counts.withLock { $0.made += 1 }
                seen.withLock { $0.append("\(id) \(gainDB) \(peakDB.map { String(format: "%.2f", $0) } ?? "nil") \(Int(rate)) \(channels)") }
                return UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 16)
            },
            freeContext: { ctx in
                counts.withLock { $0.freed += 1 }
                ctx.deallocate()
            })
        let engine = LocalEngine(processor: processor, outputVolume: 0, log: { _ in })
        let listener = collect(engine)
        _ = try await engine.play(["a", "b", "c"].enumerated().map { item(UInt64($0.offset + 1), $0.element, in: paths) },
                                  from: 0, autoplay: true)
        _ = await listener.value
        #expect(await engine.liveContexts == 0)
        let c = counts.withLock { $0 }
        #expect(c.made == 3)
        #expect(c.freed == 3)
        #expect(seen.withLock { $0 } == ["a -3.0 -12.04 48000 2", "b -3.0 -12.04 48000 2", "c -3.0 -12.04 48000 2"])
    }
}
