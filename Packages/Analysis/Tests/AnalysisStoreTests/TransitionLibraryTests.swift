import Foundation
import Library
import Synchronization
import Testing
@testable import Analysis
@testable import AnalysisStore

/// План 12: кэш анализов переходов — фоновые загрузки, признаки из базы, анализ потока, скачанного целиком.
@Suite(.serialized, .cleansTemp)
struct TransitionLibraryTests {
    final class Changes: Sendable {
        let count = Mutex(0)
        func bump() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    /// WebM ffmpeg 10 с из фикстур Packer (по пути от этого файла, без копий).
    static let webm = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "Packer/Tests/PackerTests/Fixtures/opus251-10s.webm")

    func eventually(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    func make(_ store: LibraryStore, _ changes: Changes) -> TransitionLibrary {
        TransitionLibrary(service: AnalysisService(store: store), scratchDirectory: TempFiles.url("stream-analysis"),
                          changed: { changes.bump() })
    }

    /// Промах — nil сразу и загрузка в фоне (анализа нет в базе — считается и пишется); потом — из кэша, с признаками.
    @Test func analysisLoadsInTheBackgroundThenIsCached() async throws {
        let store = try AnalysisServiceTests().makeStore()
        try AnalysisServiceTests().addClickTrack(store, version: "v1", bpm: 120, providerID: "a")
        let track = try #require(try store.allTracks().first)
        let changes = Changes()
        let library = make(store, changes)
        #expect(library.analysis(for: track) == nil)
        #expect(await eventually { library.analysis(for: track) != nil })
        #expect(changes.value == 1)
        #expect(library.analysis(for: track)?.tempo.map { abs($0.bpm - 120) < 0.1 } == true)
        #expect(library.traits(trackID: track.id).map { abs($0.bpm - 120) < 0.1 } == true)
        #expect(try store.trackAnalysis(fileVersionID: "v1") != nil)            // записан в базу
    }

    /// Признаки всех треков — из `track_analysis` одним прогревом; повторный прогрев их не перечитывает.
    @Test func warmReadsStoredTraits() async throws {
        let store = try AnalysisServiceTests().makeStore()
        try AnalysisServiceTests().addClickTrack(store, version: "v1", bpm: 100, providerID: "a")
        try AnalysisServiceTests().addClickTrack(store, version: "v2", bpm: 128, providerID: "b")
        await AnalysisService(store: store).backfill(pause: .zero)
        let tracks = try store.allTracks()
        let changes = Changes()
        let library = make(store, changes)
        library.warm(tracks)
        #expect(await eventually { tracks.allSatisfy { library.traits(trackID: $0.id) != nil } })
        let bpms = tracks.compactMap { library.traits(trackID: $0.id)?.bpm }.map { ($0 * 10).rounded() / 10 }.sorted()
        #expect(bpms == [100, 128])
        library.warm(tracks)
        try await Task.sleep(for: .milliseconds(200))
        #expect(changes.value == 1)
    }

    /// Поток, скачанный целиком: анализ в фоне по WebM (длина 10 с), временный CAF убран. Нечитаемый файл — не
    /// анализ и не повтор; очередь идёт дальше.
    @Test func wholeStreamIsAnalysedFromItsWebM() async throws {
        let store = try AnalysisServiceTests().makeStore()
        let changes = Changes()
        let scratch = TempFiles.url("stream-analysis")
        let library = TransitionLibrary(service: AnalysisService(store: store), scratchDirectory: scratch,
                                        changed: { changes.bump() })
        let broken = TempFiles.url("broken", suffix: ".webm")
        try Data("не webm".utf8).write(to: broken)
        library.prepareStream(videoID: "bad", fileURL: broken)
        library.prepareStream(videoID: "ff", fileURL: Self.webm)
        #expect(library.streamAnalysis(videoID: "ff") == nil)
        #expect(await eventually { library.streamAnalysis(videoID: "ff") != nil })
        let analysis = try #require(library.streamAnalysis(videoID: "ff"))
        #expect(abs(analysis.durationSeconds - 10) < 0.05)
        #expect(library.streamAnalysis(videoID: "bad") == nil)
        #expect(changes.value == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        library.prepareStream(videoID: "bad", fileURL: broken)                  // не повторяется
        library.prepareStream(videoID: "ff", fileURL: Self.webm)                // уже есть
        try await Task.sleep(for: .milliseconds(200))
        #expect(changes.value == 1)
    }

    @Test func resumingCanRequestStreamAnalysisAgain() async throws {
        let store = try AnalysisServiceTests().makeStore()
        let changes = Changes()
        let library = make(store, changes)
        library.retainStreamAnalyses(for: ["needed"])
        library.prepareStream(videoID: "needed", fileURL: Self.webm)
        library.retainStreamAnalyses(for: [])
        library.prepareStream(videoID: "unwanted", fileURL: Self.webm)
        library.retainStreamAnalyses(for: ["needed"])
        library.prepareStream(videoID: "needed", fileURL: Self.webm)

        #expect(await eventually { library.streamAnalysis(videoID: "needed") != nil && changes.value == 1 })
        #expect(library.streamAnalysis(videoID: "unwanted") == nil)
        #expect(changes.value == 1)
    }
}
