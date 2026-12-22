import Foundation
import Testing
import Core
import Library
import Packer
import Recognizer
import Sourcing
@testable import Downloader

struct DownloadQueueTests {
    @Test func savesYouTube251AsRemuxedTrack() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        let states = await collect(await queue.save(.kino))

        let n = Int64(raw.count)
        #expect(Array(states.dropLast()) == [.resolving, .downloading(received: 0, total: n),
                                             .downloading(received: n, total: n), .packing])
        guard case .done(let trackID) = states.last else {
            Issue.record("ожидали .done, получили \(String(describing: states.last))")
            return
        }
        let t = try #require(try store.allTracks().first)
        #expect(t.id == trackID)
        #expect(t.title == "Звезда по имени Солнце")
        #expect(t.artistName == "Кино")
        #expect(t.albumTitle == "Звезда по имени Солнце")
        #expect(t.codec == .opus)
        #expect(t.kbps == 137)                         // битрейт источника, не измеренный (storedKbps)
        #expect(abs(t.durationMs - 10_000) <= 20)
        #expect(t.gainDB <= 0)
        #expect(t.coverSHA256 != nil)
        #expect(t.fileRelativePath.hasPrefix("Music/") && t.fileRelativePath.hasSuffix(".caf"))
        #expect(try files(in: store.paths.musicDir) == [String(t.fileRelativePath.dropFirst("Music/".count))])
        #expect(try files(in: store.paths.stagingDir).isEmpty)
    }

    /// Альбом YouTube Music трека (MPREb_…) ложится в альбом библиотеки: «Моё» → альбом откроет ровно его.
    @Test func albumBrowseIDGoesToTheLibraryAlbum() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        var candidate = Candidate.kino
        candidate.albumBrowseID = "MPREb_zvezda"
        _ = await collect(await queue.save(candidate))
        #expect(try store.albums().map(\.browseID) == ["MPREb_zvezda"])
    }

    /// Исполнители строки по отдельности (план 16) ложатся в трек библиотеки — меню «К какому исполнителю?».
    @Test func artistsGoToTheLibraryTrack() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        var candidate = Candidate.kino
        candidate.artists = [ArtistCredit(name: "Кино", browseID: "UCkino")]
        _ = await collect(await queue.save(candidate))
        #expect(try store.allTracks().map(\.artists) == [[ArtistCredit(name: "Кино", browseID: "UCkino")]])
    }

    /// Анализ трека — с прохода упаковки (remux: по выходу), в track_analysis текущей версии (спека миксапов §3.3).
    @Test func savedTrackIsAnalysedInThePackPass() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        _ = await collect(await queue.save(.kino))
        let id = try #require(try store.trackID(provider: .youtube, providerID: "xK3pQ9mZ2aB"))
        let analysis = try #require(try store.currentAnalysis(trackID: id))
        #expect(analysis.analyzer == "dsp-1")
        #expect(try store.analysisBacklogCount() == 0)
    }

    @Test func alreadySavedIsDoneAtOnce() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        _ = await collect(await queue.save(.kino))
        let id = try #require(try store.trackID(provider: .youtube, providerID: "xK3pQ9mZ2aB"))
        #expect(await collect(await queue.save(.kino)) == [.done(trackID: id)])
        #expect(try store.allTracks().count == 1)
    }

    @Test(arguments: [ProcessInfo.ThermalState.serious, .critical])
    func highThermalPressureDefersOnlyTrackAnalysis(_ state: ProcessInfo.ThermalState) async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw, thermalState: { state })
        let states = await collect(await queue.save(.kino))
        let id = try #require(try store.trackID(provider: .youtube, providerID: "xK3pQ9mZ2aB"))
        #expect(states.last == .done(trackID: id))
        #expect(try store.currentAnalysis(trackID: id) == nil)
        #expect(try store.analysisBacklogCount() == 1)
        #expect(try store.allTracks().first?.peakDB != nil)
    }

    @Test func extractionFailureIsReported() async throws {
        let (queue, store) = try makeQueue(raw: Data(), error: .youtubeExtraction("signature"))
        #expect(await collect(await queue.save(.kino)) == [.resolving, .failed(.youtubeExtraction)])
        #expect(try store.allTracks().isEmpty)
    }

    /// Бот-проверка YouTube — не «защита изменилась»: свой код причины и честный текст про сеть.
    @Test func botBlockIsReportedHonestly() async throws {
        let (queue, store) = try makeQueue(raw: Data(), error: .youtubeBlocked)
        #expect(await collect(await queue.save(.kino)) == [.resolving, .failed(.youtubeBlocked)])
        #expect(try store.allTracks().isEmpty)
        #expect(DownloadFailure(SourceError.youtubeBlocked) == .youtubeBlocked)
        #expect(DownloadFailure(SourceError.youtubeBlocked, provider: .youtube) == .youtubeBlocked)
        #expect(DownloadFailure.youtubeBlocked.rawValue == "youtube_blocked")
        let text = DownloadFailure.youtubeBlocked.messageRU
        #expect(text == "YouTube временно не пускает эту сеть (проверка «не робот»). Попробуйте через сотовую сеть или VPN, либо позже")
        #expect(!text.contains("YouTubeKit"))
        #expect(DownloadFailure.youtubeBlocked.messageRU(provider: .youtube) == text)
    }

    @Test func garbageIsCorruptSourceAndLeavesNothing() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("garbage.webm"))
        let (queue, store) = try makeQueue(raw: raw)
        let states = await collect(await queue.save(.kino))
        #expect(states.last == .failed(.corruptSource))
        #expect(try files(in: store.paths.musicDir).isEmpty)
        #expect(try files(in: store.paths.stagingDir).isEmpty)
    }

    @Test func shorterThanSourceSaysIsCorrupt() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let (queue, store) = try makeQueue(raw: raw, stream: .test(length: Int64(raw.count), duration: 20))
        let states = await collect(await queue.save(.kino))
        #expect(states.last == .failed(.corruptSource))
        #expect(try files(in: store.paths.musicDir).isEmpty)
    }

    @Test func packErrorsMapToFailReasons() {
        // Контракт PackError → fail_reason (дорожная карта, раздел плана 01).
        #expect(DownloadFailure(pack: .unsupportedCodec("vorbis")) == .unsupportedCodec)
        #expect(DownloadFailure(pack: .unsupportedChannels(6)) == .unsupportedCodec)
        #expect(DownloadFailure(pack: .outOfSpace) == .noSpace)
        #expect(DownloadFailure(pack: .malformedContainer("x")) == .corruptSource)
        #expect(DownloadFailure(pack: .verificationFailed(expected: 1, actual: 2)) == .corruptSource)
        #expect(DownloadFailure(pack: .coreAudio(status: -50, call: "x")) == .packFailed)
        #expect(DownloadFailure(FetchError.http(403)) == .youtubeExtraction)
        #expect(DownloadFailure(FetchError.http(500)) == .network)
        #expect(DownloadFailure(FetchError.lengthMismatch(expected: 2, actual: 1)) == .corruptSource)
        #expect(DownloadFailure(URLError(.notConnectedToInternet)) == .network)
        #expect(DownloadFailure(CocoaError(.fileWriteOutOfSpace)) == .noSpace)
        #expect(DownloadFailure.youtubeExtraction.rawValue == "youtube_extraction")
        #expect(DownloadFailure.youtubeExtraction.messageRU == "YouTube изменил защиту — нужно обновить YouTubeKit")
    }

    // MARK: решения контроллера

    @Test func networkMessageNamesLikelyCauseAndMapsTransportErrors() {
        #expect(DownloadFailure.network.messageRU == "YouTube не отвечает — проверь сеть или VPN")
        let codes: [URLError.Code] = [.timedOut, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                                      .notConnectedToInternet, .dnsLookupFailed]
        for code in codes { #expect(DownloadFailure(URLError(code)) == .network) }
    }

    @Test func hungResolveEndsInNetworkFailureQuickly() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let source = SelectivelyHangingSource(hangingID: Candidate.kino.providerID, stream: .test(length: Int64(raw.count)))
        let (queue, store) = try makeQueue(raw: raw, source: source, resolveTimeout: 0.2)
        let started = ContinuousClock.now
        let states = await collect(await queue.save(.kino))
        #expect(states == [.resolving, .failed(.network)])
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(try store.allTracks().isEmpty)

        // Зависший resolve не держит очередь: другой трек после таймаута сохраняется.
        let other = Candidate(provider: .youtube, providerID: "other-id-1", title: "Группа крови", artist: "Кино",
                              album: nil, durationSeconds: 10, thumbnailURL: nil)
        let after = await collect(await queue.save(other))
        guard case .done = after.last else {
            Issue.record("ожидали .done после таймаута, получили \(String(describing: after.last))")
            return
        }
        #expect(try store.allTracks().count == 1)
    }

    @Test func concurrentSavesOfOneCandidateMakeOneTrack() async throws {
        let raw = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let source = CountingSource(stream: .test(length: Int64(raw.count)))
        let (queue, store) = try makeQueue(raw: raw, source: source)
        let first = await queue.save(.kino)
        let second = await queue.save(.kino)
        let a = await collect(first)
        let b = await collect(second)
        #expect(source.calls.all.count == 1)
        guard case .done(let id) = a.last else {
            Issue.record("первый поток: \(String(describing: a.last))")
            return
        }
        #expect(b == [.queued, .done(trackID: id)])   // присоединившийся сразу видит активное состояние
        #expect(try store.allTracks().count == 1)
    }

    @Test func concurrentSavesShareTheSameFailure() async throws {
        let source = CountingSource(error: .youtubeExtraction("sig"))
        let (queue, store) = try makeQueue(raw: Data(), source: source)
        let first = await queue.save(.kino)
        let second = await queue.save(.kino)
        let a = await collect(first)
        let b = await collect(second)
        #expect(source.calls.all.count == 1)
        #expect(a.last == .failed(.youtubeExtraction))
        #expect(b == [.queued, .failed(.youtubeExtraction)])
        #expect(try store.allTracks().isEmpty)
    }
}

struct DownloadLogTests {
    private func logText(_ store: LibraryStore) throws -> String {
        try String(contentsOf: DebugLog.fileURL(paths: store.paths), encoding: .utf8)
    }

    @Test func failedResolveIsLoggedWithStageAndRealError() async throws {
        let (queue, store) = try makeQueue(raw: Data(), error: .youtubeExtraction("signature-xyz"))
        _ = await collect(await queue.save(.kino))
        let lines = try logText(store).split(separator: "\n")
        #expect(lines.count == 1)
        #expect(lines[0].contains("stage=resolve"))
        #expect(lines[0].contains(Candidate.kino.providerID))
        #expect(lines[0].contains("signature-xyz"))
    }

    @Test func resolveTimeoutIsLogged() async throws {
        let source = SelectivelyHangingSource(hangingID: Candidate.kino.providerID, stream: .test(length: 1))
        let (queue, store) = try makeQueue(raw: Data(), source: source, resolveTimeout: 0.2)
        _ = await collect(await queue.save(.kino))
        let text = try logText(store)
        #expect(text.contains("stage=resolve"))
        #expect(text.contains("-1001"))   // NSURLErrorTimedOut
        #expect(text.contains("deadline=0.2s"))
    }

    @Test func http403LogsStatusAndHostButNoSignedURL() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "queue-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store = try LibraryStore(paths: StoragePaths(root: root))
        let queue = DownloadQueue(source: FakeSource(stream: .test(length: 100)), store: store,
                                  covers: CoverStore(paths: store.paths),
                                  fetcher: StreamFetcher(transport: rangeServer(Data(count: 100), status: 403)),
                                  imageTransport: imageServer(redPNG()))
        let states = await collect(await queue.save(.kino))
        #expect(states.last == .failed(.youtubeExtraction))
        let text = try logText(store)
        #expect(text.contains("stage=fetch"))
        #expect(text.contains("http 403"))
        #expect(text.contains("host=rr1---sn-test.googlevideo.com"))
        #expect(!text.contains("sig="))
        #expect(!text.contains("videoplayback"))
    }
}
