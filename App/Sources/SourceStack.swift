import Core
import Downloader
import Foundation
import Library
import Recognizer
import Sourcing
import Synchronization

/// Источники плана 06 в сборе (решение пользователя 2026-12-06: один список, источник выбирается тихо):
/// единый поиск, группа «Видео», выбор для сохранения и прослушки, очередь сохранения у каждого источника.
/// Настройки «Источников» приходят снимком в `preferences` (`AppModel.observeSourceSettings`).
/// План 29: Яндекс Музыка — вторым (поиск без токена, файл по токену импорта из Keychain); его очередь качает строго
/// по одному; что он узнал о Плюсе и входе — в `yandexEvents` (их читает импорт, `AppModel.connectYandexAudio`).
/// План 30: SoundCloud — третьим (веб-API v2 без входа; ключ веб-клиента добывается со страницы и хранится
/// в `UserDefaults` — `soundcloudClientIDKey`), запасной после Яндекса и YouTube.
struct SourceStack {
    let youtube: YouTubeSource
    let preferences: SourcePreferencesBox
    let book: OfferBook
    let status: SourceStatusBoard
    let aliases: SourceAliases
    let offerSources: [any OfferSource]
    let search: MultiSourceSearch
    /// Группа «Видео» под песнями (задача 6б).
    let videos: VideoSearch
    let suggestions: GatedSuggestions
    let picker: SourcePicker
    let router: StreamRouter
    /// Прослушка для `Listening`: поток через `router`, чей он — для «Источник: …».
    let streams: StreamRoutes
    /// Сохранение для `SaveBoard` (`SaveBoard.Downloads.router`).
    let saver: SaveRouter
    /// Плюс есть/нет, вход истёк — по ответам загрузок Яндекса.
    let yandexEvents: AsyncStream<YandexAudioEvent>

    /// youtubeQueue — очередь YouTube, которая уже есть у `AppModel` (`downloads`): у источника одна очередь.
    /// yandexToken — токен импорта (Keychain), читается при каждой загрузке с Яндекса.
    init(
        youtube: YouTubeSource, youtubeQueue: DownloadQueue, preferences: SourcePreferences,
        paths: StoragePaths,
        store: LibraryStore, covers: CoverStore, yandexToken: @escaping @Sendable () -> String?
    ) {
        let box = SourcePreferencesBox(preferences)
        let book = OfferBook()
        let status = SourceStatusBoard()
        let (yandexEvents, yandexMailbox) = AsyncStream.makeStream(
            of: YandexAudioEvent.self,
            bufferingPolicy: .bufferingNewest(8))
        // Порядок = порядок переключателей в Настройках; первый — основной источник поиска.
        let downloadSources: [any OfferSource] = [
            YouTubeOffers(youtube),
            YandexSource(token: yandexToken, events: { yandexMailbox.yield($0) }),
            SoundCloudSource(
                clientID: SoundCloudClientID(
                    load: {
                        UserDefaults.standard.string(forKey: SourceStack.soundcloudClientIDKey)
                    },
                    save: {
                        UserDefaults.standard.set($0, forKey: SourceStack.soundcloudClientIDKey)
                    })),
            ArchiveSource(),
            JamendoSource(clientID: { box.current.jamendoKey }),
        ]
        let sources = downloadSources + [ZaycevSource()]
        let picker = SourcePicker(sources: downloadSources, preferences: box, book: book)
        let router = StreamRouter(sources: sources, preferences: box, book: book)
        let aliases = SourceAliases(
            file: paths.applicationSupport.appending(path: "source-aliases.json"))
        self.youtube = youtube
        self.preferences = box
        self.book = book
        self.status = status
        self.aliases = aliases
        self.offerSources = sources
        self.search = MultiSourceSearch(
            sources: sources, preferences: box, book: book, status: status,
            prefetcher: youtube)
        self.videos = VideoSearch(youtube: youtube, preferences: box, book: book)
        self.suggestions = GatedSuggestions(base: youtube, preferences: box)
        self.picker = picker
        self.router = router
        self.streams = StreamRoutes(router: router, youtube: youtube)
        self.saver = SaveRouter(
            queues: Self.downloadQueues(
                for: downloadSources, youtube: youtubeQueue, store: store, covers: covers),
            picker: picker, aliases: aliases, store: store,
            youtubeBlocked: { [block = youtube.block] in block.isBlocked })
        self.yandexEvents = yandexEvents
    }

    private static func downloadQueues(
        for sources: [any OfferSource], youtube: DownloadQueue, store: LibraryStore,
        covers: CoverStore
    ) -> [Provider: DownloadQueue] {
        var queues: [Provider: DownloadQueue] = [.youtube: youtube]
        for source in sources where queues[source.provider] == nil {
            // «Скачать альбом» и окно очереди используют одну последовательную очередь Яндекса.
            queues[source.provider] = DownloadQueue(
                source: source, store: store, covers: covers,
                maxConcurrent: source.provider == .yandex ? 1 : DownloadQueue.defaultMaxConcurrent)
        }
        return queues
    }

    /// Источники для переключателей, по порядку.
    var providers: [Provider] { offerSources.map(\.provider) }

    /// Ключ веб-клиента SoundCloud (публичный `client_id` из скриптов soundcloud.com, не секрет пользователя):
    /// переживает перезапуск, чтобы первый поиск не ждал страницу и скрипт; отказ API (401/403) его обновит.
    static let soundcloudClientIDKey = "plastinka.soundcloud.clientID"
}

/// Прослушка через тихий выбор (`Listening.resolve` и `forget`): помнит, чей поток добыт для строки, —
/// для «Источник: … · поток» в «⋯» плеера и чтобы забыть ссылку у того, кто её дал.
final class StreamRoutes: Sendable {
    let router: StreamRouter
    let youtube: YouTubeSource
    /// По ключу строки (Candidate.id): чей поток играет (у строки YouTube это может быть трек Archive).
    private let routed = Mutex<[String: Candidate]>([:])

    init(router: StreamRouter, youtube: YouTubeSource) {
        self.router = router
        self.youtube = youtube
    }

    func resolve(_ display: Candidate) async throws -> PlayableStream {
        try await resolveRoute(display).stream
    }

    func resolveRoute(_ display: Candidate, allowPriorityLookup: Bool = true) async throws
        -> RoutedStream
    {
        let stream = try await router.playableStream(
            for: display, allowPriorityLookup: allowPriorityLookup)
        routed.withLock { $0[display.id] = stream.candidate }
        return stream
    }

    func markCachedYouTube(_ display: Candidate) {
        routed.withLock { $0[display.id] = display }
    }

    func refreshYouTube(_ videoID: String) async throws -> ByteLink {
        youtube.forgetStream(providerID: videoID)
        guard let link = try await youtube.playableStream(providerID: videoID).bytes?.link else {
            throw ByteFetchError.noLink
        }
        return link
    }

    /// Ссылка из кэша не заиграла (403 после смены IP, срок вышел). Кэш ссылок есть только у YouTube.
    func forget(_ display: Candidate) {
        guard let stream = routed.withLock({ $0[display.id] }), stream.provider == .youtube else {
            return
        }
        youtube.forgetStream(providerID: stream.providerID)
    }

    /// Чей поток добыт для строки; nil — ещё не добыт.
    func provider(of displayID: String) -> Provider? {
        routed.withLock { $0[displayID]?.provider }
    }
}
