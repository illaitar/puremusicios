import AVFoundation
import Foundation
import Synchronization
import Testing
import Core
import Library
@testable import Player

/// План 19: потоки на своём движке. Реальный вывод Mac, громкость 0; байты — фейковый googlevideo (`GatedServer`).
@MainActor @Suite(.serialized, .realOutput, .cleansTemp)
struct EngineStreamTests {
    static let data = StreamFixtures.ffmpeg
    static let id = "youtube:ffvid"
    static let source = StreamFixtures.source(id: "ffvid", length: data.count)

    static func item(bytes: ByteSource?) -> StreamItem {
        // url — локальный AAC: им играет AVQueuePlayer, если поток уходит на прежний путь.
        StreamItem(id: id, title: "Поток", artist: "Артист", durationSeconds: 10, durationIsExact: true,
                   url: StreamPlaybackTests.fixture, artworkURL: nil, bytes: bytes)
    }

    func makeEngine(_ paths: StoragePaths, server: GatedServer, opus: Bool = true) -> PlayerEngine {
        let engine = PlayerEngine(paths: paths, savedTracks: .engine(nil, outputVolume: 0))
        engine.nowPlayingSink = { _, _, _ in }
        engine.byteStore = StreamFixtures.store(server.transport)
        let link = StreamLink(url: StreamPlaybackTests.fixture, durationSeconds: 10, bytes: opus ? Self.source : nil)
        engine.streamLinks = StreamLinks(resolve: { _ in link }, forget: { _ in })
        return engine
    }

    func wait(_ seconds: Double, until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1_000))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Прослушка с Opus — на своём движке: звук идёт, длительность точная (Info), перемотка вперёд работает.
    @Test func listenedStreamPlaysOnTheEngine() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let server = GatedServer(Self.data)
        let engine = makeEngine(paths, server: server)
        await engine.playStream(Self.item(bytes: Self.source))
        #expect(engine.currentEntry?.isStream == true && engine.failure == nil)
        #expect(abs((engine.nowPlaying?.durationSeconds ?? 0) - 10) < 0.1)
        await wait(3) { engine.sync(); return engine.elapsedSeconds > 0.5 }
        #expect(engine.elapsedSeconds > 0.5)
        await engine.seek(to: 7)
        await wait(2) { engine.sync(); return engine.elapsedSeconds > 7.2 }
        #expect(engine.elapsedSeconds > 7.2 && engine.elapsedSeconds < 9.5)
        engine.pause()
        await engine.settleEngine()
    }

    /// Голод: байты после первого куска задержаны — «Буферизация…», позиция стоит; пришли — звук дальше.
    @Test func starvedStreamBuffersThenResumes() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let server = GatedServer(Self.data, holdFrom: 65_536)
        let engine = makeEngine(paths, server: server)
        await engine.playStream(Self.item(bytes: Self.source))
        await wait(8) { engine.isBuffering }
        #expect(engine.isBuffering)
        engine.sync()
        let at = engine.elapsedSeconds
        #expect(at > 1 && at < 4.5)                       // первые 64 КБ ≈ 4 с звука
        server.release()
        await wait(4) { !engine.isBuffering }
        await wait(2) { engine.sync(); return engine.elapsedSeconds > at + 0.5 }
        #expect(!engine.isBuffering && engine.elapsedSeconds > at + 0.5)
        engine.pause()
        await engine.settleEngine()
    }

    /// Трек, за ним поток: поток готовится, пока играет трек, и встаёт в план движка за ним — стык без перезапуска.
    @Test func fileThenStreamIsGapless() async throws {
        let (paths, tracks) = try EngineFixtures.makeLibrary([("a", 2, 48_000)])
        let server = GatedServer(Self.data)
        let engine = makeEngine(paths, server: server)
        _ = await engine.play([.track(tracks[0]), .stream(StreamRequest(Self.item(bytes: nil)))], startAt: 0)
        await wait(1.5) { false }
        #expect(await engine.local!.plannedTokens.count == 2)         // поток уже за треком, до его конца
        await wait(3) { engine.sync(); return engine.currentIndex == 1 && engine.elapsedSeconds > 0.3 }
        #expect(engine.currentIndex == 1 && engine.failure == nil)
        engine.pause()
        await engine.settleEngine()
    }

    /// Пауза во время буферизации — обычная пауза, без «Буферизации…»; «играть» — снова ждём байт, пришли — звук.
    @Test func pauseWhileBufferingThenResume() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let server = GatedServer(Self.data, holdFrom: 65_536)
        let engine = makeEngine(paths, server: server)
        await engine.playStream(Self.item(bytes: Self.source))
        await wait(8) { engine.isBuffering }
        #expect(engine.isBuffering)
        engine.pause()
        await engine.settleEngine()
        await wait(1) { !engine.isBuffering }
        #expect(!engine.isBuffering && !engine.isPlaying)
        engine.resume()
        await engine.settleEngine()
        await wait(2) { engine.isBuffering }
        #expect(engine.isBuffering)                       // байт всё ещё нет — снова ждём, а не тишина «играет»
        engine.sync()
        let at = engine.elapsedSeconds
        server.release()
        await wait(4) { engine.sync(); return !engine.isBuffering && engine.elapsedSeconds > at + 0.5 }
        #expect(!engine.isBuffering && engine.elapsedSeconds > at + 0.5)
        engine.pause()
        await engine.settleEngine()
    }

    /// Буферизация и новая очередь: «Буферизация…» прежнего потока не залипает на новом треке.
    @Test func newQueueClearsBuffering() async throws {
        let (paths, tracks) = try EngineFixtures.makeLibrary([("a", 2, 48_000)])
        let server = GatedServer(Self.data, holdFrom: 65_536)
        let engine = makeEngine(paths, server: server)
        await engine.playStream(Self.item(bytes: Self.source))
        await wait(8) { engine.isBuffering }
        #expect(engine.isBuffering)
        await engine.play([tracks[0]], startAt: 0)
        await engine.settleEngine()
        await wait(2) { engine.sync(); return engine.elapsedSeconds > 0.3 }
        #expect(!engine.isBuffering && engine.current?.id == "a" && engine.elapsedSeconds > 0.3)
        server.release()
        engine.pause()
        await engine.settleEngine()
    }

    /// Поток на движке кормит тот же измеритель уровней узла, что и файлы («живая обложка», план 11).
    @Test func streamFeedsTheLevelMeter() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let engine = makeEngine(paths, server: GatedServer(Self.data))
        let meter = try #require(engine.levelMeter)
        meter.setEnabled(true)
        defer { meter.setEnabled(false) }
        let before = meter.count
        await engine.playStream(Self.item(bytes: Self.source))
        await wait(3) { meter.count > before + 10 }
        #expect(meter.count > before + 10)
        #expect(meter.frames(after: before).contains { $0.rmsDB > -60 })   // звук, а не тишина
        engine.pause()
        await engine.settleEngine()
    }

    /// Запись целиком в хранилище — поток очереди играет своим движком без сети: ссылка не нужна, resolve не зовётся.
    @Test func completeEntryPlaysOffline() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let engine = PlayerEngine(paths: paths, savedTracks: .engine(nil, outputVolume: 0))
        engine.nowPlayingSink = { _, _, _ in }
        let store = StreamFixtures.store()                     // сети нет
        try store.entry(ByteKey(videoID: "ffvid", itag: "251")).ingest(Self.data, at: 0, length: Int64(Self.data.count))
        engine.byteStore = store
        engine.streamLinks = StreamLinks(resolve: { _ in throw URLError(.notConnectedToInternet) }, forget: { _ in })
        _ = await engine.play([.stream(StreamRequest(Self.item(bytes: nil)))], startAt: 0)
        #expect(engine.failure == nil && engine.currentPlayerItem == nil)
        await wait(3) { engine.sync(); return engine.elapsedSeconds > 0.5 }
        #expect(engine.elapsedSeconds > 0.5)
        #expect(abs((engine.nowPlaying?.durationSeconds ?? 0) - 10) < 0.1)
        engine.pause()
        await engine.settleEngine()
    }

    @Test(arguments: ["preferred", "offline", "invalid"])
    func manualPriorityConsultsRouterBeforeCompleteYouTubeCache(scenario: String) async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let engine = PlayerEngine(paths: paths, savedTracks: .engine(nil, outputVolume: 0))
        engine.nowPlayingSink = { _, _, _ in }
        let store = StreamFixtures.store()
        try store.entry(ByteKey(videoID: "ffvid", itag: "251"))
            .ingest(Self.data, at: 0, length: Int64(Self.data.count))
        engine.byteStore = store
        var resolved = 0
        var usedCache = false
        engine.streamLinks = StreamLinks(resolve: { _ in
            resolved += 1
            if scenario == "offline" { throw URLError(.notConnectedToInternet) }
            let url = scenario == "invalid" ? paths.caches.appending(path: "missing.m4a") : StreamPlaybackTests.fixture
            return StreamLink(url: url, durationSeconds: 10, provider: .soundcloud)
        }, forget: { _ in }, youtubeCache: { _ in .fallback }, didUseYouTubeCache: { _ in usedCache = true })
        _ = await engine.play([.stream(StreamRequest(Self.item(bytes: nil)))], startAt: 0)
        #expect(engine.failure == nil)
        #expect(resolved == 1)
        #expect(usedCache == (scenario != "preferred"))
        #expect((engine.currentPlayerItem == nil) == (scenario != "preferred"))
        engine.pause()
        await engine.settleEngine()
    }

    @Test func priorityChangeDropsPreparedUpcomingStreamWithoutRestartingCurrentFile() async throws {
        let (paths, tracks) = try EngineFixtures.makeLibrary([("current", 8, 48_000)])
        let engine = makeEngine(paths, server: GatedServer(Self.data))
        let store = try #require(engine.byteStore)
        try store.entry(ByteKey(videoID: "ffvid", itag: "251"))
            .ingest(Self.data, at: 0, length: Int64(Self.data.count))
        var manual = false
        var resolved = 0
        engine.streamLinks = StreamLinks(resolve: { _ in
            resolved += 1
            return StreamLink(url: StreamPlaybackTests.fixture, durationSeconds: 10, provider: .soundcloud)
        }, forget: { _ in }, youtubeCache: { _ in manual ? .fallback : .first }, deferUntilStart: { _ in manual })
        let entries: [QueueEntry.Content] = [.track(tracks[0]), .stream(StreamRequest(Self.item(bytes: nil)))]
        _ = await engine.play(entries, startAt: 0)
        await wait(0.7) { false }
        #expect(await engine.local?.plannedTokens.count == 2)
        engine.sync()
        let elapsed = engine.elapsedSeconds
        manual = true
        engine.streamRoutingChanged()
        await engine.settleEngine()
        engine.sync()
        #expect(engine.current?.id == "current" && engine.elapsedSeconds >= elapsed - 0.1)
        #expect(await engine.local?.plannedTokens.count == 1)
        #expect(resolved == 0)
        engine.next()
        await wait(3) { engine.currentPlayerItem != nil }
        #expect(engine.currentEntry?.isStream == true && engine.currentPlayerItem != nil)
        #expect(resolved == 1)
        engine.pause()
        await engine.settleEngine()
    }

    @Test func queuePlayerDiscoversNextStreamWhenThePreviousTrackEnds() async throws {
        let (paths, tracks) = try EngineFixtures.makeLibrary([("previous", 1.5, 48_000)])
        let player = PlayerEngine(paths: paths)
        player.nowPlayingSink = { _, _, _ in }
        var resolved = 0
        player.streamLinks = StreamLinks(resolve: { _ in
            resolved += 1
            return StreamLink(url: StreamPlaybackTests.fixture, durationSeconds: 10, provider: .soundcloud)
        }, forget: { _ in }, deferUntilStart: { _ in true })
        let entries: [QueueEntry.Content] = [.track(tracks[0]), .stream(StreamRequest(Self.item(bytes: nil)))]
        _ = await player.play(entries, startAt: 0)
        #expect(player.current?.id == "previous" && resolved == 0)
        await wait(5) { player.currentIndex == 1 && player.isPlaying && resolved > 0 }
        #expect(player.currentIndex == 1 && player.isPlaying && resolved == 1)
        player.pause()
    }

    /// У видео нет Opus (ссылка без записи) — прежний путь AVQueuePlayer, движок пуст.
    @Test func noOpusFallsBackToQueuePlayer() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let engine = makeEngine(paths, server: GatedServer(Self.data), opus: false)
        _ = await engine.play([.stream(StreamRequest(Self.item(bytes: nil)))], startAt: 0)
        #expect(engine.currentPlayerItem != nil)
        #expect(await engine.local!.plannedTokens.isEmpty)
        engine.pause()
        await engine.settleEngine()
    }

    /// Тап по потоку очереди: пока добывается ссылка, трек уже показан (nowPlaying, текущий) и «Загружаю…»
    /// (`isLoadingStream`); зазвучал — загрузки нет. У трека библиотеки загрузки не бывает.
    @Test func tappedStreamShowsLoadingUntilItStarts() async throws {
        let (paths, tracks) = try EngineFixtures.makeLibrary([("a", 2, 48_000)])
        let server = GatedServer(Self.data)
        let engine = makeEngine(paths, server: server)
        let gate = AsyncStream<Void>.makeStream()
        let link = StreamLink(url: StreamPlaybackTests.fixture, durationSeconds: 10, bytes: Self.source)
        engine.streamLinks = StreamLinks(resolve: { _ in
            for await _ in gate.stream { break }
            return link
        }, forget: { _ in })
        let start = Task { await engine.play([.stream(StreamRequest(Self.item(bytes: nil)))], startAt: 0) }
        await wait(2) { engine.isLoadingStream }
        #expect(engine.isLoadingStream)
        #expect(engine.nowPlaying?.id == Self.id && engine.currentIndex == 0)
        gate.continuation.yield()
        _ = await start.value
        #expect(!engine.isLoadingStream && engine.failure == nil)
        _ = await engine.play([.track(tracks[0])], startAt: 0)
        #expect(!engine.isLoadingStream)
        engine.pause()
        await engine.settleEngine()
    }

    /// Предзагрузка → тап: файл уже целиком в хранилище — поток играет сразу, resolve на тапе не зовётся вовсе.
    @Test func prefetchedStreamPlaysWithoutResolve() async throws {
        let (paths, _) = try EngineFixtures.makeLibrary([])
        let server = GatedServer(Self.data)
        let store = StreamFixtures.store(server.transport)
        let request = StreamRequest(Self.item(bytes: nil))
        let prefetch = StreamPrefetch(store: store, links: PrefetchLinks(resolve: { _ in
            StreamLink(url: StreamPlaybackTests.fixture, durationSeconds: 10, bytes: Self.source)
        }), pacer: PrefetchPacer(gap: 0), conditions: PrefetchConditions(network: .unmetered, active: true))
        defer { prefetch.stop() }
        prefetch.update(.home, [request])
        await wait(5) { store.complete(videoID: "ffvid") != nil }
        let engine = PlayerEngine(paths: paths, savedTracks: .engine(nil, outputVolume: 0))
        engine.nowPlayingSink = { _, _, _ in }
        engine.byteStore = store
        let resolves = Mutex(0)
        engine.streamLinks = StreamLinks(resolve: { _ in
            resolves.withLock { $0 += 1 }
            throw URLError(.notConnectedToInternet)
        }, forget: { _ in })
        let started = ContinuousClock.now
        _ = await engine.play([.stream(request)], startAt: 0)
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(engine.failure == nil && resolves.withLock { $0 } == 0)
        await wait(3) { engine.sync(); return engine.elapsedSeconds > 0.3 }
        #expect(engine.elapsedSeconds > 0.3)
        engine.pause()
        await engine.settleEngine()
    }
}
