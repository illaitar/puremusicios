import Foundation
import Synchronization
import Testing
import Core
import Downloader
import Library
import Sourcing
@testable import Presentation

/// Фоновая сессия для тестов: запоминает поставленные куски и отменённые.
final class HandoffTransport: BackgroundTransport {
    private let state = Mutex<(started: [String], cancelled: Set<String>)>(([], []))

    var tickets: [BackgroundTicket] { state.withLock { $0.started }.compactMap(BackgroundTicket.decode) }
    var descriptions: [String] { state.withLock { $0.started } }
    var cancelled: Set<String> { state.withLock { $0.cancelled } }

    func start(_ request: URLRequest, description: String) { state.withLock { $0.started.append(description) } }
    func running() async -> [String] { [] }
    func cancel(_ descriptions: Set<String>) { state.withLock { $0.cancelled.formUnion(descriptions) } }
}

/// Отдача очереди в фон (план 05b) поверх настоящей библиотеки, хранилища байтов и подделки доски.
@MainActor
@Suite(.serialized, .cleansTemp)
struct BackgroundHandoffTests {
    static let t0 = Date(timeIntervalSince1970: 1_796_493_700)
    nonisolated static let length: Int64 = 1_000

    struct Rig {
        let store: LibraryStore
        let fake: FakeDownloads
        let board: SaveBoard
        let jobs: DownloadJobs
        let net: HandoffTransport
        let fetcher: BackgroundFetcher
        let handoff: BackgroundHandoff
        let resolved: Resolved
        let bytes: ByteStore
        let lists: LibraryLists
    }

    /// Какие строки ушли в resolve.
    final class Resolved: Sendable {
        private let state = Mutex<[String]>([])
        func add(_ id: String) { state.withLock { $0.append(id) } }
        var all: [String] { state.withLock { $0 } }
    }

    nonisolated static func source(_ id: String, host: String = "rr1---sn-a.googlevideo.com") -> ByteSource {
        ByteSource(key: ByteKey(videoID: id, itag: "251"),
                   link: ByteLink(url: URL(string: "https://\(host)/videoplayback?id=\(id)")!, contentLength: length),
                   durationSeconds: 200)
    }

    /// noOpus — строки без Opus (resolve отдаёт nil); live — у этих видео живая ссылка в хранилище; fresh — обновление
    /// ссылки удаётся.
    func rig(noOpus: Set<String> = [], live: Set<String> = [], fresh: Bool = true,
             allowsLookahead: @escaping @Sendable () -> Bool = { true }) throws -> Rig {
        let store = try LibraryStore(paths: StoragePaths(root: TempFiles.url("handoff")))
        let fake = FakeDownloads()
        let board = SaveBoard(downloads: fake.downloads)
        let t0 = Self.t0
        let lists = LibraryLists(store: store, board: board, now: { t0 })
        let jobs = DownloadJobs(store: store, board: board, now: { t0 })
        let bytes = ByteStore(directory: TempFiles.url("handoff-bytes"),
                              transport: { _ in throw URLError(.notConnectedToInternet) }, pause: { _ in })
        let net = HandoffTransport()
        let fetcher = BackgroundFetcher(store: bytes, transport: net, refresh: { _, key in
            guard fresh else { throw URLError(.badServerResponse) }
            return Self.source(key.videoID, host: "rr2---sn-b.googlevideo.com")
        })
        let resolved = Resolved()
        let handoff = BackgroundHandoff(store: store, board: board, jobs: jobs, fetcher: fetcher,
                                        live: { bytes.live(videoID: $0) },
                                        allowsLookahead: allowsLookahead,
                                        resolve: { candidate in
                                            resolved.add(candidate.providerID)
                                            return noOpus.contains(candidate.providerID) ? nil : Self.source(candidate.providerID)
                                        })
        for id in live { fetcher.remember(Self.source(id)) }
        return Rig(store: store, fake: fake, board: board, jobs: jobs, net: net, fetcher: fetcher, handoff: handoff,
                   resolved: resolved, bytes: bytes, lists: lists)
    }

    @Test func disabledYouTubeLookaheadKeepsPendingJobsAndAvoidsNewTransfers() async throws {
        let allowed = Mutex(false)
        let r = try rig(live: ["cached"], allowsLookahead: { allowed.withLock { $0 } })
        try seed(r, "cached", minutes: 0)
        try seed(r, "fresh", minutes: 1)
        await r.handoff.warmLinks()
        await r.handoff.handOff()
        #expect(r.resolved.all.isEmpty && r.net.tickets.isEmpty)
        #expect(try r.store.downloadJobCounts().queued == 2)
        allowed.withLock { $0 = true }
        await r.handoff.handOff()
        #expect(Set(r.net.tickets.map(\.key.videoID)) == ["cached", "fresh"])
    }

    func seed(_ r: Rig, _ id: String, minutes: Double) throws {
        let date = Self.t0.addingTimeInterval(minutes * 60)
        try r.store.place(PendingTrack(song(id)), in: .liked, at: date)
        try r.store.enqueueDownloadJob(provider: .youtube, providerID: id, intent: "test", at: date)
    }

    func saves(_ r: Rig, _ id: String) -> Int {
        r.fake.calls.filter { $0 == "save:\(id)@\(DownloadJobs.group)" }.count
    }

    func pieceFile() throws -> URL {
        let url = TempFiles.url("handoff-piece", suffix: ".tmp")
        try Data(repeating: 7, count: Int(Self.length)).write(to: url)
        return url
    }

    /// Уход с экрана — мгновенно, только живые ссылки; ссылки ближайших держатся живыми заранее (`warmLinks`);
    /// в фоне — resolve остальных. Без Opus — не берётся.
    @Test func handsOffRunningAndNextQueuedJobs() async throws {
        let r = try rig(noOpus: ["a"], live: ["e"])
        for (index, id) in ["a", "b", "c", "d", "e"].enumerated() { try seed(r, id, minutes: Double(index)) }
        await r.jobs.start()
        #expect(await eventually { ["e", "d", "c"].allSatisfy { saves(r, $0) == 1 } && r.board.active.count == 3 })
        await r.handoff.handOff(resolve: false)                                       // уход с экрана: без сети
        #expect(r.net.tickets.map(\.key.videoID) == ["e"])
        #expect(r.resolved.all.isEmpty)
        await r.handoff.warmLinks()                                                   // на переднем плане: b, a
        #expect(r.resolved.all == ["b", "a"])
        #expect(r.net.tickets.count == 1)                                             // ссылки — не байты
        await r.handoff.handOff(resolve: false)
        #expect(Set(r.net.tickets.map(\.key.videoID)) == ["e", "b"])
        await r.handoff.handOff()                                                     // в фоне: resolve d, c
        #expect(Set(r.net.tickets.map(\.key.videoID)) == ["e", "d", "c", "b"])
        #expect(r.net.tickets.allSatisfy { $0.range == 0..<Self.length })
        #expect(Set(r.resolved.all) == ["d", "c", "b", "a"])
        #expect(r.handoff.inBackground == 4)
        // Второй раз — ничего нового: куски уже у системы.
        await r.handoff.handOff()
        #expect(r.net.tickets.count == 4)
        #expect(try r.store.downloadJobCounts().active == 3)                           // база не тронута
    }

    /// Вызов во время отдачи не теряется: его флаги складываются, и оба вызова возвращаются после общего итога.
    @Test func overlappingCallsMergeTheirWishes() async throws {
        let r = try rig()
        for (index, id) in ["a", "b"].enumerated() { try seed(r, id, minutes: Double(index)) }
        async let quick: Void = r.handoff.handOff(lookahead: false, resolve: false)
        async let full: Void = r.handoff.handOff()
        _ = await (quick, full)
        #expect(Set(r.net.tickets.map(\.key.videoID)) == ["a", "b"])
    }

    /// Докачанные целиком (ждут слота упаковки) — не в счёт шести ближайших: цепочка фона не встаёт.
    @Test func completeEntriesDoNotUseUpTheLookahead() async throws {
        let r = try rig()
        for index in 0..<8 { try seed(r, "j\(index)", minutes: Double(index)) }
        for id in ["j7", "j6"] {
            let entry = r.bytes.entry(ByteKey(videoID: id, itag: "251"))
            entry.prepare(Self.source(id))
            try entry.ingest(Data(repeating: 1, count: Int(Self.length)), at: 0, length: Self.length)
        }
        await r.handoff.handOff()
        #expect(Set(r.net.tickets.map(\.key.videoID)) == ["j5", "j4", "j3", "j2", "j1", "j0"])
    }

    /// «Остановить загрузки»: очередь на паузе — фон не берёт ничего, куски у системы отменяются.
    @Test func stoppedQueueHandsOffNothingAndCancelsPieces() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        await r.handoff.handOff()
        #expect(r.net.tickets.count == 1)
        r.jobs.stopAll()
        r.handoff.stopAll()
        #expect(r.net.cancelled == Set(r.net.descriptions))
        #expect(r.handoff.inBackground == 0)
        await r.handoff.handOff()
        #expect(r.net.tickets.count == 1)
    }

    /// Запись докачалась в фоне — задача, ждущая повтора после сбоя сети, берётся сразу (часы стоят), и сохранение
    /// идёт снова: его `storedStream` найдёт запись целиком.
    @Test func bytesArrivedMakeTheJobReadyAtOnce() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .failed(.network), finish: true)
        #expect(await eventually { r.jobs.nextRetry == Self.t0.addingTimeInterval(30) })
        await r.handoff.handOff()
        let description = try #require(r.net.descriptions.first)
        let verdict = r.fetcher.accept(description: description, status: 206, contentRange: "bytes 0-999/1000",
                                       file: try pieceFile())
        #expect(verdict == .ingested(candidateID: "youtube:a", key: ByteKey(videoID: "a", itag: "251"), complete: true))
        await r.fetcher.follow(verdict)
        #expect(await eventually { saves(r, "a") == 2 })
        #expect(r.handoff.inBackground == 0)
    }

    /// Ссылка истекла, новую не дали — причина по-русски; итог сохранения на переднем плане её снимает.
    /// Перекачка (копия, Яндекс), доехавшая через фон: байты пришли в хранилище, упаковка — обычным сохранением очереди,
    /// итог идёт тем же `settlePending`; без распознавания и с метаданными копии/Яндекса.
    @Test(arguments: ["backup", "yandex"]) func jobFinishedThroughTheBackgroundKeepsItsMetadata(intent: String) async throws {
        let r = try rig()
        var verdicts: [String: Bool] = [:]
        r.board.onSaved = { [weak board = r.board] candidate, _ in
            verdicts[candidate.providerID] = board?.wantsRecognition(candidate) == true
        }
        let date = Self.t0
        let pending = PendingTrack(provider: .youtube, providerID: "a", title: "Своё имя", artistName: "Свой артист",
                                   albumTitle: "Свой альбом", durationMs: 200_000, thumbnailURL: nil)
        try r.store.place(pending, in: .liked, at: date)
        try r.store.enqueueDownloadJob(provider: .youtube, providerID: "a", intent: intent, at: date)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .failed(.network), finish: true)
        #expect(await eventually { r.jobs.nextRetry == Self.t0.addingTimeInterval(30) })
        await r.handoff.handOff()
        let description = try #require(r.net.descriptions.first)
        let verdict = r.fetcher.accept(description: description, status: 206, contentRange: "bytes 0-999/1000",
                                       file: try pieceFile())
        await r.fetcher.follow(verdict)
        #expect(await eventually { saves(r, "a") == 2 })
        // Упаковка из хранилища: трек с названием ролика и каналом.
        let name = UUID().uuidString.lowercased()
        let url = FileNaming.temporaryURL(base: r.store.paths.musicDir.appending(path: name), ext: "caf")
        try Data(repeating: 7, count: 1_000).write(to: url)
        let version = PackedVersion(id: name, temporaryURL: url, codec: .opus, kbps: 137, mode: .remux, step: .transparent,
                                    sizeBytes: 1_000, loudnessLUFS: -9, peakDB: -0.5, gainDB: -5)
        let passport = Passport(provider: .youtube, providerID: "a",
                                source: SourceInfo(codec: .opus, container: .webm, kbps: 137, lossless: false,
                                                   sampleRate: 48_000), fetchedAt: Self.t0)
        let trackID = try r.store.commitVersion(version, newTrack: NewTrack(
            title: "Название (Official Video)", artistName: "ChannelVEVO", albumTitle: nil, durationMs: 200_000,
            passport: passport, cover: nil))
        r.fake.send("a", .done(trackID: trackID), finish: true)
        #expect(await eventually { verdicts["a"] != nil })
        #expect(verdicts["a"] == false)
        let store = r.store
        let settled = await eventually {
            let track = (try? store.allTracks())?.first { $0.id == trackID }
            return track?.title == "Своё имя" && track?.artistName == "Свой артист" && track?.albumTitle == "Свой альбом"
        }
        #expect(settled)
    }

    @Test func expiredLinkShowsRussianReasonUntilTheSaveEnds() async throws {
        let r = try rig(fresh: false)
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        await r.handoff.handOff()
        let description = try #require(r.net.descriptions.first)
        await r.fetcher.follow(r.fetcher.accept(description: description, status: 403, contentRange: nil,
                                                file: try pieceFile()))
        #expect(await eventually { r.handoff.failedCount == 1 })
        #expect(r.handoff.lastFailure == "Ссылка YouTube истекла — докачаю, когда откроешь приложение")
        await r.handoff.handOff()
        #expect(r.net.descriptions == [description])
        #expect(r.handoff.failedCount == 1)
        r.fake.send("a", .done(trackID: "t1"), finish: true)
        #expect(await eventually { r.handoff.failedCount == 0 && r.handoff.lastFailure == nil })
    }

    @Test func reasonsAreRussian() {
        #expect(BackgroundHandoff.message(.network) == "Сеть пропала в фоне — докачаю, когда откроешь приложение")
        #expect(BackgroundHandoff.message(.http(404)) == "YouTube ответил ошибкой 404 — докачаю, когда откроешь приложение")
        #expect(BackgroundHandoff.message(.badResponse) == "YouTube прислал не тот кусок — докачаю, когда откроешь приложение")
        #expect(BackgroundHandoff.message(.disk) == "Не хватает места на iPhone")
    }
}
