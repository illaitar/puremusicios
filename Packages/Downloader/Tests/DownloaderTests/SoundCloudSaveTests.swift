import Foundation
import Testing
import Core
import Library
import Packer
import Recognizer
import Sourcing
@testable import Downloader

/// Источник очереди, который записывает, кого и в каком порядке просили отдать файл (общий журнал на все очереди).
struct OrderedSource: MusicSource {
    let provider: Provider
    var stream: ResolvedStream? = nil
    var error: Error? = nil
    let calls: Recorder<Provider>
    func search(_ query: String) async throws -> [Candidate] { [] }
    func resolve(providerID: String) async throws -> ResolvedStream {
        calls.append(provider)
        if let error { throw error }
        return stream!
    }
}

/// Сохранение с SoundCloud (план 30): части HLS AAC 160 подряд в один файл → сразу Opus/CAF, паспорт `soundcloud`;
/// цепочка «у Яндекса нет прав → YouTube не пускает → SoundCloud»; ремикс за трек не принимается; отрывок не
/// сохраняется. Сеть подделана: части — фикстура Packer `sc-hls/` (10 с, AAC 160 fMP4).
@Suite(.cleansTemp)
struct SoundCloudSaveTests {
    /// Строка YouTube Music «Daft Punk — One More Time» (10 с — как фикстура).
    static let row = Candidate(provider: .youtube, providerID: "FGBhQbmPwH8", title: "One More Time", artist: "Daft Punk",
                               album: "Discovery", durationSeconds: 10,
                               thumbnailURL: URL(string: "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj"))
    static let yandexTwin = SourceOffer(
        candidate: Candidate(provider: .yandex, providerID: "38633712", title: "One More Time", artist: "Daft Punk",
                             album: "Discovery", durationSeconds: 10, thumbnailURL: nil,
                             artists: [ArtistCredit(name: "Daft Punk")]),
        saveQuality: .yandexExpected, streamQuality: .yandexExpected)
    static let soundcloudID = "199428706/daft-punk-id/daft-punk-one-more-time"
    static let artwork = URL(string: "https://i1.sndcdn.com/artworks-000111-abcdef-t500x500.jpg")!
    static let soundcloudTrack = Candidate(provider: .soundcloud, providerID: soundcloudID, title: "One More Time",
                                           artist: "Daft Punk", album: nil, durationSeconds: 10, thumbnailURL: artwork)
    static let soundcloudOffer = offer(soundcloudTrack, uploader: "Daft Punk")
    static let remix = offer(Candidate(provider: .soundcloud, providerID: "1774337781/maesic/one-more-time-remix",
                                       title: "One More Time (Maesic Remix)", artist: "Daft Punk", album: nil,
                                       durationSeconds: 10, thumbnailURL: artwork), uploader: "Maesic")

    static func offer(_ candidate: Candidate, uploader: String?) -> SourceOffer {
        SourceOffer(candidate: candidate, saveQuality: SourceQuality(codec: .aac, kbps: 160),
                    streamQuality: SourceQuality(codec: .aac, kbps: 160), uploader: uploader)
    }

    static let partNames = ["init.mp4", "data000.m4s", "data001.m4s", "data002.m4s"]
    static let cdn = "https://playback.media-streaming.soundcloud.cloud/FIXTURE/aac_160k/x"

    /// Что вернул бы `SoundCloudSource.resolve`: плейлист, части, полная длительность из карточки.
    static func soundcloudStream(fullSeconds: Double = 10) -> ResolvedStream {
        var stream = ResolvedStream(url: URL(string: "\(cdn)/playlist.m3u8?Policy=FIXTURE")!,
                                    source: SourceInfo(codec: .aac, container: .mp4, kbps: 160, lossless: false, sampleRate: 0),
                                    formatID: "aac_160k", contentLength: nil, durationSeconds: fullSeconds, fileExtension: "m4a")
        stream.parts = partNames.map { URL(string: "\(cdn)/\($0)?Policy=FIXTURE&Signature=FIXTURE")! }
        return stream
    }

    struct Setup {
        let router: SaveRouter
        let store: LibraryStore
        let aliases: SourceAliases
        let calls: Recorder<Provider>
        let partRequests: Recorder<URL>
        let imageRequests: Recorder<URL>
        let youtubeLookups: LookupSource
        let yandexLookups: LookupSource
        let soundcloudLookups: LookupSource
        let soundcloudQueue: DownloadQueue
    }

    /// Три очереди над одной библиотекой: Яндекс (по умолчанию — «нет прав и другого выпуска»), YouTube (по умолчанию —
    /// стена сети), SoundCloud (части `sc-hls/`). offers — строка в книге поиска (nil — строка не из поиска).
    func setup(display: Candidate, offers: [SourceOffer]?,
               yandexError: Error? = SourceAccessError.gone(.yandex),
               youtubeError: Error? = SourceError.youtubeBlocked,
               soundcloudError: Error? = nil, fullSeconds: Double = 10, step: QualityStep = .transparent,
               youtubeLookup: [SourceOffer] = [], yandexLookup: [SourceOffer] = [], soundcloudLookup: [SourceOffer] = [],
               prefs: SourcePreferences = SourcePreferences(yandex: .ready), youtubeBlocked: Bool = false,
               originalArtworkStatus: Int = 200) throws -> Setup {
        let root = TempFiles.url("sc-save")
        let store = try LibraryStore(paths: StoragePaths(root: root))
        let covers = CoverStore(paths: store.paths)
        let calls = Recorder<Provider>()
        var parts: [String: Data] = [:]
        for name in Self.partNames { parts[name] = try Data(contentsOf: PackerFixture.url("sc-hls/\(name)")) }
        let partBodies = parts
        let partRequests = Recorder<URL>()
        let partServer: StreamFetcher.Transport = { request in
            let url = request.url!
            partRequests.append(url)
            let body = partBodies[url.lastPathComponent]
            return (body ?? Data(), HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                                    headerFields: nil)!)
        }
        let png = redPNG(side: 600)
        let imageRequests = Recorder<URL>()
        let images: StreamFetcher.Transport = { request in
            let url = request.url!
            imageRequests.append(url)
            let status = url.lastPathComponent.contains("-original") ? originalArtworkStatus : 200
            return (status == 200 ? png : Data(),
                    HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let opus = try Data(contentsOf: PackerFixture.url("opus251-10s.webm"))
        let mp3 = try Data(contentsOf: PackerFixture.url("mp3-128-10s.mp3"))
        let yandex = DownloadQueue(source: OrderedSource(provider: .yandex, stream: YandexSaveTests.yandexStream(),
                                                         error: yandexError, calls: calls),
                                   store: store, covers: covers,
                                   fetcher: StreamFetcher(transport: imageServer(mp3)),
                                   imageTransport: images, step: step, maxConcurrent: 1)
        let youtube = DownloadQueue(source: OrderedSource(provider: .youtube, stream: .test(length: Int64(opus.count)),
                                                          error: youtubeError, calls: calls),
                                    store: store, covers: covers, fetcher: StreamFetcher(transport: rangeServer(opus)),
                                    imageTransport: images, step: step)
        let soundcloud = DownloadQueue(source: OrderedSource(provider: .soundcloud,
                                                             stream: Self.soundcloudStream(fullSeconds: fullSeconds),
                                                             error: soundcloudError, calls: calls),
                                       store: store, covers: covers, fetcher: StreamFetcher(transport: partServer),
                                       imageTransport: images, step: step)
        let book = OfferBook()
        if let offers { book.record([MergedTrack(display: display, offers: offers)]) }
        let aliases = SourceAliases(file: root.appending(path: "source-aliases.json"))
        let youtubeLookups = LookupSource(provider: .youtube, lookupOffers: youtubeLookup)
        let yandexLookups = LookupSource(provider: .yandex, lookupOffers: yandexLookup)
        let soundcloudLookups = LookupSource(provider: .soundcloud, lookupOffers: soundcloudLookup)
        let picker = SourcePicker(sources: [youtubeLookups, yandexLookups, soundcloudLookups],
                                  preferences: SourcePreferencesBox(prefs), book: book, lookupDeadline: 1)
        let router = SaveRouter(queues: [.yandex: yandex, .youtube: youtube, .soundcloud: soundcloud], picker: picker,
                                aliases: aliases, store: store, youtubeBlocked: { youtubeBlocked })
        return Setup(router: router, store: store, aliases: aliases, calls: calls, partRequests: partRequests,
                     imageRequests: imageRequests, youtubeLookups: youtubeLookups, yandexLookups: yandexLookups,
                     soundcloudLookups: soundcloudLookups, soundcloudQueue: soundcloud)
    }

    func savedTrackID(_ states: [RoutedState]) -> String? {
        if case .done(let trackID)? = states.last?.state { return trackID }
        Issue.record("ожидали .done, получили \(String(describing: states.last))")
        return nil
    }

    // MARK: - Цепочка

    /// Поручение пользователя: у Яндекса нет прав (и другого выпуска нет), YouTube не пускает сеть — трек
    /// сохраняется с SoundCloud, сразу в наш формат, с провенансом SoundCloud.
    @Test func yandexNoRightsYouTubeBlockedSoundCloudSaves() async throws {
        let s = try setup(display: Self.row,
                          offers: [YouTubeOffers.offer(Self.row), Self.yandexTwin, Self.soundcloudOffer])
        let states = await collectRouted(await s.router.save(Self.row))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.yandex, .youtube, .soundcloud])                 // порядок попыток
        #expect(states.last?.provider == .soundcloud)
        #expect(states.contains(RoutedState(state: .packing, provider: .soundcloud)))

        let details = try #require(try s.store.trackDetails(id: trackID))
        #expect(details.provider == .soundcloud)
        #expect(details.providerID == Self.soundcloudID)
        #expect(details.source == SourceInfo(codec: .aac, container: .mp4, kbps: 160, lossless: false, sampleRate: 0))
        #expect(details.codec == .opus)                                          // «сразу в наш формат»
        #expect(details.kbps == 128)                                             // «Прозрачно»
        #expect(details.mode == .encode)
        #expect(details.fileRelativePath.hasSuffix(".caf"))
        #expect(abs(details.durationMs - 10_000) <= 100)
        #expect(details.title == "One More Time")                                // как в строке
        // Части — по порядку, подпись CDN не тронута; сырой файл не остался.
        #expect(s.partRequests.all.map(\.lastPathComponent) == Self.partNames)
        #expect(try files(in: s.store.paths.stagingDir).isEmpty)
        #expect(try files(in: s.store.paths.musicDir).allSatisfy { $0.hasSuffix(".caf") })
        #expect(s.aliases.target(of: Self.row.id) == "soundcloud:\(Self.soundcloudID)")
        #expect(s.router.failedProvider(of: Self.row.id) == nil)
    }

    /// У строки нет предложения SoundCloud: Яндекс и YouTube упали — поиск после сбоя находит SoundCloud.
    @Test func fallbackFindsSoundCloudAfterAllFailed() async throws {
        let s = try setup(display: Self.row, offers: [YouTubeOffers.offer(Self.row), Self.yandexTwin],
                          soundcloudLookup: [Self.soundcloudOffer])
        let states = await collectRouted(await s.router.save(Self.row))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.yandex, .youtube, .soundcloud])
        #expect(s.soundcloudLookups.lookups.all == [Self.row.id])
        #expect(s.yandexLookups.lookups.all.isEmpty && s.youtubeLookups.lookups.all.isEmpty)   // их уже пробовали
        #expect(try s.store.trackDetails(id: trackID)?.provider == .soundcloud)
        #expect(s.aliases.target(of: Self.row.id) == "soundcloud:\(Self.soundcloudID)")
    }

    /// Поиск после сбоя нашёл только ремикс — это другая запись: не сохраняем, причина — стена YouTube.
    @Test func remixIsNotUsedAsFallback() async throws {
        let s = try setup(display: Self.row, offers: [YouTubeOffers.offer(Self.row), Self.yandexTwin],
                          soundcloudLookup: [Self.remix])
        let states = await collectRouted(await s.router.save(Self.row))
        #expect(states.last == RoutedState(state: .failed(.youtubeBlocked), provider: .youtube))
        #expect(!s.calls.all.contains(.soundcloud))
        #expect(s.partRequests.all.isEmpty)
        #expect(try s.store.allTracks().isEmpty)
    }

    /// Ремикс, выбранный сам по себе (своя строка «Поиска»), сохраняется как он сам.
    @Test func remixRowSavesItself() async throws {
        let s = try setup(display: Self.remix.candidate, offers: [Self.remix])
        let states = await collectRouted(await s.router.save(Self.remix.candidate))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.soundcloud])
        let details = try #require(try s.store.trackDetails(id: trackID))
        #expect(details.provider == .soundcloud)
        #expect(details.title == "One More Time (Maesic Remix)")
        #expect(s.aliases.target(of: Self.remix.candidate.id) == nil)
    }

    // MARK: - Ступень и отрывок

    /// «Максимум»: Opus 160 был бы раздуванием AAC 160 — файл остаётся как есть.
    @Test func maximumStepKeepsAAC160AsIs() async throws {
        let s = try setup(display: Self.soundcloudTrack, offers: nil, step: .max)
        let states = await collectRouted(await s.router.save(Self.soundcloudTrack))
        let trackID = try #require(savedTrackID(states))
        let details = try #require(try s.store.trackDetails(id: trackID))
        #expect(details.provider == .soundcloud)
        #expect(details.codec == .aac)
        #expect(details.mode == .passthrough)
        #expect(details.kbps == 160)
        #expect(details.fileRelativePath.hasSuffix(".m4a"))
        #expect(abs(details.durationMs - 10_000) <= 100)
        #expect(try files(in: s.store.paths.stagingDir).isEmpty)
    }

    /// Карточка обещала 30 с, а пришло 10 (отрывок под видом трека) — не сохраняется, честная причина.
    @Test func previewLengthIsRejected() async throws {
        let s = try setup(display: Self.soundcloudTrack, offers: nil, fullSeconds: 30)
        let states = await collectRouted(await s.router.save(Self.soundcloudTrack))
        #expect(states.last == RoutedState(state: .failed(.corruptSource), provider: .soundcloud))
        #expect(s.router.failedProvider(of: Self.soundcloudTrack.id) == .soundcloud)
        #expect(DownloadFailure.corruptSource.messageRU(provider: .soundcloud)
                == "SoundCloud отдал не весь трек — длительность не совпала")
        #expect(try s.store.allTracks().isEmpty)
        #expect(try files(in: s.store.paths.musicDir).isEmpty)
        #expect(try files(in: s.store.paths.stagingDir).isEmpty)
    }

    /// Закрыт для страны (`policy: BLOCK`) — своя причина, не «попробуй позже».
    @Test func blockedTrackIsRegionBlocked() async throws {
        let s = try setup(display: Self.soundcloudTrack, offers: nil,
                          soundcloudError: SourceAccessError.regionBlocked(.soundcloud))
        let states = await collectRouted(await s.router.save(Self.soundcloudTrack))
        #expect(states.last == RoutedState(state: .failed(.regionBlocked), provider: .soundcloud))
        #expect(s.partRequests.all.isEmpty)
    }

    // MARK: - Пауза сети YouTube

    @Test(arguments: [false, true])
    func manualPriorityDownloadsSoundCloudFirst(whileYouTubeIsPaused: Bool) async throws {
        let prefs = SourcePreferences(yandex: .ready, priority: [.soundcloud, .yandex, .youtube])
        let youtube = SourcePicker.assumed(Self.row)
        let s = try setup(display: Self.row, offers: [youtube, Self.yandexTwin, Self.soundcloudOffer],
                          prefs: prefs, youtubeBlocked: whileYouTubeIsPaused)
        let group = whileYouTubeIsPaused ? SaveRouter.backgroundGroup : nil
        let states = await collectRouted(await s.router.save(Self.row, group: group))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.soundcloud])
        #expect(s.soundcloudLookups.lookups.all.isEmpty && s.yandexLookups.lookups.all.isEmpty)
        #expect(try s.store.trackDetails(id: trackID)?.provider == .soundcloud)
    }

    @Test func manualFallbackChecksMissingYandexBeforeKnownSoundCloud() async throws {
        let settings = SourcePreferences(yandex: .ready, priority: [.youtube, .yandex, .soundcloud])
        let s = try setup(display: Self.row, offers: [SourcePicker.assumed(Self.row), Self.soundcloudOffer],
                          yandexError: nil, yandexLookup: [Self.yandexTwin], prefs: settings)
        let trackID = try #require(savedTrackID(await collectRouted(await s.router.save(Self.row))))
        #expect(s.calls.all == [.youtube, .yandex])
        #expect(s.yandexLookups.lookups.all == [Self.row.id])
        #expect(try s.store.trackDetails(id: trackID)?.provider == .yandex)
    }

    /// Фоновая задача YouTube при паузе, в Яндекс не вошли — уверенное совпадение у SoundCloud; YouTube не тронут.
    @Test func backgroundJobDuringYouTubePauseIsRescuedBySoundCloud() async throws {
        let s = try setup(display: Self.row, offers: nil, soundcloudLookup: [Self.soundcloudOffer],
                          prefs: SourcePreferences(yandex: .signedOut), youtubeBlocked: true)
        let states = await collectRouted(await s.router.save(Self.row, group: SaveRouter.backgroundGroup))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.soundcloud])                                    // ни YouTube, ни Яндекса
        #expect(s.youtubeLookups.lookups.all.isEmpty && s.yandexLookups.lookups.all.isEmpty)
        #expect(try s.store.trackDetails(id: trackID)?.provider == .soundcloud)
        #expect(s.aliases.target(of: Self.row.id) == "soundcloud:\(Self.soundcloudID)")
        let log = try String(contentsOf: DebugLog.fileURL(paths: s.store.paths), encoding: .utf8)
        #expect(log.contains("youtube paused, via=soundcloud:\(Self.soundcloudID)"))
        #expect(!log.contains("Signature") && !log.contains("client_id"))
    }

    /// При паузе Яндекс (вошли) первым, SoundCloud — следом: один поиск у обоих, попытки по порядку сохранения.
    @Test func backgroundJobTriesYandexThenSoundCloud() async throws {
        let s = try setup(display: Self.row, offers: nil, yandexLookup: [Self.yandexTwin],
                          soundcloudLookup: [Self.soundcloudOffer], youtubeBlocked: true)
        let states = await collectRouted(await s.router.save(Self.row, group: SaveRouter.backgroundGroup))
        let trackID = try #require(savedTrackID(states))
        #expect(s.calls.all == [.yandex, .soundcloud])
        #expect(s.yandexLookups.lookups.all == [Self.row.id] && s.soundcloudLookups.lookups.all == [Self.row.id])
        #expect(try s.store.trackDetails(id: trackID)?.provider == .soundcloud)
    }

    /// При паузе SoundCloud нашёл только ремикс — отсрочка, как раньше.
    @Test func backgroundJobWithOnlyRemixStaysDeferred() async throws {
        let s = try setup(display: Self.row, offers: nil, soundcloudLookup: [Self.remix],
                          prefs: SourcePreferences(yandex: .signedOut), youtubeBlocked: true)
        let states = await collectRouted(await s.router.save(Self.row, group: SaveRouter.backgroundGroup))
        #expect(states.last == RoutedState(state: .failed(.youtubeBlocked), provider: .youtube))
        #expect(s.calls.all.isEmpty)
    }

    /// SoundCloud выключен в «Источниках» — при паузе его не ищут.
    @Test func disabledSoundCloudIsNotSearchedDuringPause() async throws {
        let prefs = SourcePreferences(yandex: .signedOut).setting(.soundcloud, enabled: false)
        let s = try setup(display: Self.row, offers: nil, soundcloudLookup: [Self.soundcloudOffer], prefs: prefs,
                          youtubeBlocked: true)
        let states = await collectRouted(await s.router.save(Self.row, group: SaveRouter.backgroundGroup))
        #expect(states.last == RoutedState(state: .failed(.youtubeBlocked), provider: .youtube))
        #expect(s.soundcloudLookups.lookups.all.isEmpty)
        #expect(s.calls.all.isEmpty)
    }

    // MARK: - Обложка

    /// Своя строка SoundCloud: обложка — оригинал (самый большой), источник обложки — SoundCloud.
    @Test func coverTriesOriginalThenLargeArtwork() async throws {
        let s = try setup(display: Self.soundcloudTrack, offers: nil)
        let trackID = try #require(savedTrackID(await collectRouted(await s.router.save(Self.soundcloudTrack))))
        #expect(s.imageRequests.all.map(\.lastPathComponent) == ["artworks-000111-abcdef-original.jpg"])
        #expect(try s.store.allTracks().first { $0.id == trackID }?.coverSHA256 != nil)
        #expect(await s.soundcloudQueue.fetchCover(Self.soundcloudTrack)?.source == .soundcloud)

        // Оригинала нет — 500×500 той же обложки.
        let t = try setup(display: Self.soundcloudTrack, offers: nil, originalArtworkStatus: 404)
        let second = try #require(savedTrackID(await collectRouted(await t.router.save(Self.soundcloudTrack))))
        #expect(t.imageRequests.all.map(\.lastPathComponent)
                == ["artworks-000111-abcdef-original.jpg", "artworks-000111-abcdef-t500x500.jpg"])
        #expect(try t.store.allTracks().first { $0.id == second }?.coverSHA256 != nil)
        let record = await t.soundcloudQueue.fetchCover(Self.soundcloudTrack)
        #expect(record?.source == .soundcloud)
        #expect(record.map { $0.width == 600 && $0.height == 600 } == true)
    }

    @Test func coverURLsOnlyExpandSoundCloud() {
        #expect(CoverSource.forThumbnail(Self.artwork) == .soundcloud)
        #expect(CoverSource.coverURLs(for: Self.artwork).map(\.lastPathComponent)
                == ["artworks-000111-abcdef-original.jpg", "artworks-000111-abcdef-t500x500.jpg"])
        let youtube = Self.row.thumbnailURL!
        #expect(CoverSource.coverURLs(for: youtube) == [youtube])
        let avatar = URL(string: "https://i1.sndcdn.com/avatars-000139637419-zpe8sj-t500x500.jpg")!
        #expect(CoverSource.coverURLs(for: avatar).count == 2)
    }

    // MARK: - Тексты

    @Test func messagesAreHonest() {
        let p = Provider.soundcloud
        #expect(DownloadFailure(access: .subscriptionRequired(p)).messageRU(provider: p)
                == "SoundCloud отдаёт только 30-секундный отрывок (целиком — по подписке Go+) — отрывок не сохраняю")
        #expect(DownloadFailure(access: .regionBlocked(p)) == .regionBlocked)
        #expect(DownloadFailure.regionBlocked.messageRU(provider: p) == "SoundCloud закрыл этот трек для твоей страны")
        #expect(DownloadFailure(rawValue: "region_blocked") == .regionBlocked)
        #expect(DownloadFailure(access: .gone(p)).messageRU(provider: p) == "SoundCloud не отдал трек — попробуй позже")
        #expect(DownloadFailure(FetchError.http(403), provider: p) == .sourceUnavailable)  // подпись CDN истекла
        #expect(DownloadFailure.network.messageRU(provider: p) == "SoundCloud не отвечает — проверь сеть")
        #expect(DownloadFailure(access: .noUsableAudio(p)).messageRU(provider: p)
                == "SoundCloud: нет звука в поддерживаемом формате")
        #expect(DownloadFailure.corruptSource.messageRU(provider: p)
                == "SoundCloud отдал не весь трек — длительность не совпала")
        // Тексты Яндекса не изменились.
        #expect(DownloadFailure.subscriptionRequired.messageRU(provider: .yandex)
                == "Нужна подписка Плюс — без неё Яндекс отдаёт только 30-секундный отрывок")
    }
}
