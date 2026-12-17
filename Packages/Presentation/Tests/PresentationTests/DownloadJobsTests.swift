import Foundation
import Synchronization
import Testing
import Core
import Downloader
import Library
import Sourcing
@testable import Presentation

/// Часы теста: стоят, пока тест их не сдвинет.
final class JobClock: Sendable {
    private let value: Mutex<Date>

    init(_ start: Date) { value = Mutex(start) }

    var now: Date { value.withLock { $0 } }

    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// Постоянная очередь загрузок поверх настоящей библиотеки и подделки очереди (план 09, решение 4).
@MainActor
@Suite(.serialized, .cleansTemp)
struct DownloadJobsTests {
    static let t0 = Date(timeIntervalSince1970: 1_796_493_700)

    struct Rig {
        let store: LibraryStore
        let fake: FakeDownloads
        let board: SaveBoard
        let lists: LibraryLists
        let jobs: DownloadJobs
        let clock: JobClock
    }

    func rig(block: YouTubeBlock? = nil, yandexReady: Bool = false) throws -> Rig {
        let store = try LibraryStore(paths: StoragePaths(root: TempFiles.url("jobs")))
        let fake = FakeDownloads()
        let board = SaveBoard(downloads: fake.downloads)
        let t0 = Self.t0
        let lists = LibraryLists(store: store, board: board, now: { t0 })
        let clock = JobClock(Self.t0)
        let jobs = DownloadJobs(store: store, board: board, now: { clock.now },   // после списков (решение 4)
                                youtubeBlockedUntil: { block?.blockedUntil }, yandexCanRescue: { yandexReady })
        return Rig(store: store, fake: fake, board: board, lists: lists, jobs: jobs, clock: clock)
    }

    /// Ожидающий лайк (дата t0 + minutes) с задачей очереди.
    func seed(_ r: Rig, _ id: String, minutes: Double) throws {
        let date = Self.t0.addingTimeInterval(minutes * 60)
        try r.store.place(PendingTrack(song(id)), in: .liked, at: date)
        try r.store.enqueueDownloadJob(provider: .youtube, providerID: id, intent: "test", at: date)
    }

    func saves(_ r: Rig, _ id: String) -> Int {
        r.fake.calls.filter { $0 == "save:\(id)@\(DownloadJobs.group)" }.count
    }

    @Test func userPauseSurvivesRelaunchUntilExplicitResume() async throws {
        let r = try rig()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch() -> DownloadJobs {
            DownloadJobs(store: r.store, board: SaveBoard(downloads: r.fake.downloads), defaults: defaults)
        }
        let initial = launch()
        #expect(!initial.paused)
        try seed(r, "a", minutes: 0)
        initial.stopAll()
        let restarted = launch()
        await restarted.start()
        await restarted.pump()
        #expect(restarted.paused)
        #expect(saves(r, "a") == 0)
        #expect(restarted.counts.left == 1)
        await restarted.resume()
        #expect(await eventually { saves(r, "a") == 1 })
        #expect(!launch().paused)
        defaults.removePersistentDomain(forName: suite)
        #expect(launch().paused)
    }

    @Test func threeAtATimeFreshestFirstNextAfterAFinish() async throws {
        let r = try rig()
        for (index, id) in ["a", "b", "c", "d"].enumerated() { try seed(r, id, minutes: Double(index)) }
        await r.jobs.start()
        #expect(await eventually {
            Set(r.fake.calls) == ["save:d@download-jobs", "save:c@download-jobs", "save:b@download-jobs"]
        })
        r.fake.send("c", .failed(.unsupportedCodec), finish: true)              // не повторяется
        #expect(await eventually { saves(r, "a") == 1 && r.jobs.counts.failed == 1 })
        #expect(r.jobs.nextRetry == nil)
    }

    @Test func networkFailureRetriesTwiceThenWaitsForTheUser() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .failed(.network), finish: true)
        #expect(await eventually { r.jobs.nextRetry == Self.t0.addingTimeInterval(30) })
        r.clock.advance(30)
        await r.jobs.pump()
        #expect(await eventually { saves(r, "a") == 2 })
        r.fake.send("a", .failed(.network), finish: true)
        #expect(await eventually { r.jobs.nextRetry == Self.t0.addingTimeInterval(150) })
        r.clock.advance(120)
        await r.jobs.pump()
        #expect(await eventually { saves(r, "a") == 3 })
        r.fake.send("a", .failed(.network), finish: true)
        #expect(await eventually { r.jobs.counts.failed == 1 && r.jobs.nextRetry == nil })
        await r.jobs.retryFailed()
        #expect(await eventually { saves(r, "a") == 4 })
    }

    /// Бот-проверка YouTube: не сбой задачи — отложена на 30 мин, попытки не тратятся (лесенка 30/120 с не про это).
    @Test func botBlockDefersForThirtyMinutesWithoutSpendingAttempts() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        for round in 1...4 {                                                     // больше трёх попыток лесенки
            #expect(await eventually { saves(r, "a") == round })
            r.fake.send("a", .failed(.youtubeBlocked), finish: true)
            let due = Self.t0.addingTimeInterval(Double(round) * 1800)
            #expect(await eventually { r.jobs.nextRetry == due && r.jobs.counts.failed == 0 })
            r.clock.advance(1799)
            await r.jobs.pump()
            #expect(saves(r, "a") == round)                                      // рано
            r.clock.advance(1)
            await r.jobs.pump()
        }
        #expect(await eventually { saves(r, "a") == 5 })
        #expect(DownloadJobs.jobOutcome(.failed(.youtubeBlocked))
                == .deferred(reason: "youtube_blocked", delay: YouTubeBlock.windowSeconds))
        #expect(DownloadJobs.isRetryable(.youtubeBlocked))
    }

    /// Пока стоит пауза сети YouTube, задачи YouTube фоном не берутся; пауза снята — идут.
    @Test func youTubeJobsWaitWhileTheNetworkPauseStands() async throws {
        let t0 = Self.t0
        let block = YouTubeBlock(now: { t0 })
        block.markBlocked()
        let r = try rig(block: block)
        try seed(r, "a", minutes: 0)
        #expect(r.jobs.isYouTubeBlocked)
        await r.jobs.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(saves(r, "a") == 0 && r.jobs.counts.queued == 1)
        block.clear()
        #expect(!r.jobs.isYouTubeBlocked)
        await r.jobs.pump()
        #expect(await eventually { saves(r, "a") == 1 })
    }

    /// Яндекс работает: при паузе сети YouTube задача берётся, дальше решает `SaveRouter` (Яндекс или отсрочка без траты
    /// попытки); отсрочка — тот же итог, что и раньше.
    @Test func youTubeJobsAreTakenDuringThePauseWhenYandexCanRescue() async throws {
        let t0 = Self.t0
        let block = YouTubeBlock(now: { t0 })
        block.markBlocked()
        let r = try rig(block: block, yandexReady: true)
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .failed(.youtubeBlocked), finish: true)                // у роутера альтернативы не нашлось
        #expect(await eventually { r.jobs.nextRetry == t0.addingTimeInterval(1800) && r.jobs.counts.failed == 0 })
    }

    /// Сохранилось с Яндекса под ключом строки YouTube: задача закрыта, строка ожидающая — на месте скачанного.
    @Test func rescuedJobClosesAsDone() async throws {
        let t0 = Self.t0
        let block = YouTubeBlock(now: { t0 })
        block.markBlocked()
        let r = try rig(block: block, yandexReady: true)
        try seed(r, "a", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .done(trackID: "t-a"), finish: true)
        #expect(await eventually { r.jobs.counts.done == 1 && r.jobs.counts.left == 0 })
    }

    @Test func noSpacePausesUntilResume() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        try seed(r, "b", minutes: 1)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 && saves(r, "b") == 1 })
        r.fake.send("a", .failed(.noSpace), finish: true)
        #expect(await eventually { r.jobs.paused && r.fake.calls.contains("cancelGroup:download-jobs") })
        #expect(r.jobs.error == DownloadJobs.noSpaceMessage)
        #expect(await eventually { r.jobs.counts.failed == 2 })                 // a — место, b — остановлен паузой
        await r.jobs.resume()
        #expect(await eventually { saves(r, "a") == 2 && saves(r, "b") == 2 })
        #expect(r.jobs.error == nil && !r.jobs.paused)
    }

    @Test func restartPicksUpInterruptedJobs() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        _ = try r.store.takeDownloadJobs(limit: 3, now: Self.t0)               // «качалась», приложение убили
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
    }

    @Test func resumePendingLeavesQueueRowsToTheQueue() async throws {
        let r = try rig()
        try seed(r, "a", minutes: 0)
        try r.store.place(PendingTrack(song("b")), in: .liked, at: Self.t0)     // ♥ плана 16, без очереди
        await r.lists.resumePending()
        #expect(await eventually { r.fake.calls == ["save:b"] })
    }

    // MARK: - Перекачка и распознавание видео (fix4)

    /// Видео YouTube без альбома (то, что распознаёт план 04); у перекачки его нет, пока идёт сохранение.
    func videoSong(_ id: String) -> Candidate { song(id, album: nil) }

    func seedVideo(_ r: Rig, _ id: String, intent: String, minutes: Double) throws {
        let date = Self.t0.addingTimeInterval(minutes * 60)
        try r.store.place(PendingTrack(videoSong(id)), in: .liked, at: date)
        try r.store.enqueueDownloadJob(provider: .youtube, providerID: id, intent: intent, at: date)
    }

    /// Что слушатель `onSaved` видит в момент «сохранено»: распознавание нужно или нет.
    func recognitionVerdicts(_ r: Rig) -> VerdictLog {
        let log = VerdictLog()
        r.board.onSaved = { [weak board = r.board] candidate, _ in
            log.append(candidate.providerID, board?.wantsRecognition(candidate) == true)
        }
        return log
    }

    @Test func restoredAndYandexJobsNeverTriggerRecognition() async throws {
        let r = try rig()
        let log = recognitionVerdicts(r)
        try seedVideo(r, "a", intent: "backup", minutes: 0)
        try seedVideo(r, "b", intent: "yandex", minutes: 1)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 && saves(r, "b") == 1 })
        r.fake.send("a", .done(trackID: "ta"), finish: true)
        r.fake.send("b", .done(trackID: "tb"), finish: true)
        #expect(await eventually { log.entries.count == 2 })
        #expect(log.entries["a"] == false && log.entries["b"] == false)
        // Признак не залипает: после сохранения то же видео, сохранённое пользователем, распознаётся. Признак
        // снимается, когда поток состояний закрылся, — это чуть позже `onSaved`, поэтому ждём.
        #expect(await eventually { r.board.wantsRecognition(videoSong("a")) })
    }

    @Test func aNormalVideoSaveStillTriggersRecognition() async throws {
        let r = try rig()
        let log = recognitionVerdicts(r)
        try seedVideo(r, "a", intent: "test", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        r.fake.send("a", .done(trackID: "ta"), finish: true)
        #expect(await eventually { log.entries.count == 1 })
        #expect(log.entries["a"] == true)
        // Песня YouTube Music (с альбомом) по-прежнему не распознаётся.
        #expect(!r.board.wantsRecognition(song("m")))
    }

    @Test func restoredFlagDropsWhenTheJobIsStopped() async throws {
        let r = try rig()
        try seedVideo(r, "a", intent: "backup", minutes: 0)
        await r.jobs.start()
        #expect(await eventually { saves(r, "a") == 1 })
        #expect(!r.board.wantsRecognition(videoSong("a")))
        r.board.stop(videoSong("a"))
        #expect(r.board.wantsRecognition(videoSong("a")))
    }
}

/// Журнал решений слушателя `onSaved` (главный актор).
@MainActor
final class VerdictLog {
    private(set) var entries: [String: Bool] = [:]
    func append(_ id: String, _ wanted: Bool) { entries[id] = wanted }
}
