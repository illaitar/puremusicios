import AnalysisStore
import Foundation
import Observation
import Core
import Downloader
import Equalizer
import Library
import Player
import Presentation
import Recognizer
import Settings
import Sourcing

/// Вкладки корня: нужны, чтобы «Альбом» из «Сейчас играет» переключал на «Поиск».
enum AppTab: Hashable {
    case home, search, mine, settings
}

/// Сборка зависимостей и маршруты: вкладка, «Сейчас играет», стеки «Поиска» и «Моё». Сохранения — SaveBoard,
/// прослушка потоком — Listening, страницы — их модели (Presentation).
@MainActor @Observable
final class AppModel {
    let paths: StoragePaths
    let store: LibraryStore
    let downloads: DownloadQueue
    let player: PlayerEngine
    /// Эквалайзер (планы 10, 10b): профиль по выходу; сохранённые треки — в узле своего движка плеера, поток (и
    /// сохранённые треки при выключенном «Новом движке») — tap, пока эквалайзер нужен; лента измерителей для плана 11.
    let eq: EQController
    let search: SearchModel
    let covers: CoverCache
    let source: YouTubeSource
    /// План 19: общее хранилище байтов потоков (Caches/Streams): плеер, радио наперёд, поиск, сохранение.
    let bytes: ByteStore
    /// Настройки (UserDefaults, «plastinka.*»); секции «Настроек» берут их из окружения.
    let settings: SettingsStore
    /// ⤓, «Скачать альбом», «Скачать всё», «Остановить»: состояние сохранения каждого трека.
    let board: SaveBoard
    /// Слушать без сохранения: спиннер строки, «Загружаю…» в мини-плеере, причина сбоя.
    let listening: Listening
    /// Источники плана 06: единый поиск, «Видео», тихий выбор источника для сохранения и прослушки.
    let sources: SourceStack
    /// Импорт своих файлов («Моё» → «＋», «Открыть в Пластинке»).
    let importer: ImportModel
    /// Тост «Следующим: …» / «В конце очереди: …» (план 16).
    let notice = Notice()
    /// Строки потоков, поставленных в очередь или включённых прослушкой: по ним добывается ссылка и «Сохранить».
    /// Не private: радио (AppModel+Radio) кладёт сюда свои строки до постановки в очередь (план 14).
    @ObservationIgnored var streamCandidates: [String: Candidate] = [:]
    /// Библиотека глазами радио (`queueContents(for:)`): собирается один раз на версию `tracks`, а не на каждую строку
    /// потока при тапе — 25 строк «Плейлиста дня» перестраивали её по разу на поток (заморозка тапа).
    @ObservationIgnored var radioLibraryCache: RadioLibrary?
    /// Разовый проход «квадратные обложки» (AppModel+SquareCovers): идёт ли, и просили ли ещё один после него.
    @ObservationIgnored var squareCoversTask: Task<Void, Never>?
    @ObservationIgnored var squareCoversAgain = false
    /// «Мне нравится» и плейлисты (план 16): снимок списков, ♥, ожидающие треки.
    let lists: LibraryLists
    /// План 09: постоянная очередь загрузок и переезд из Яндекс Музыки (AppModel+Yandex).
    let downloadJobs: DownloadJobs
    let yandex: YandexImport
    /// План 05b: загрузки очереди докачиваются в фоне (AppModel+BackgroundDownloads).
    let backgroundDownloads: BackgroundHandoff
    /// Радио (план 14): станция от трека или исполнителя и «Продолжать похожим».
    let radio: RadioStation
    /// Места очереди, поставленные радио: метка «радио» на «Сейчас играет».
    var radioSlots: Set<UUID> = [] {
        didSet { player.refreshTransitions() }    // план 12: входящий радио — в области переходов
    }
    /// Места очереди «Моей волны по коллекции» (AppModel+Collection): кнопка «Моё» знает, что играет она.
    var collectionWaveSlots: Set<UUID> = []
    /// Правки листа «Очередь» по одной (AppModel+Queue): каждая ждёт предыдущую.
    @ObservationIgnored var queueEditTail: Task<Void, Never>?
    /// Тексты песен (план 13): «Текст» на «Сейчас играет»; новый трек библиотеки получает текст сразу.
    let lyrics: LyricsBoard
    /// Распознавание сохранённых видео и шторка «Скачано с YouTube» (план 04).
    let recognition: RecognitionBoard
    /// Журнал прослушиваний (план 03): события плеера → строки `plays` (AppModel+Journal).
    @ObservationIgnored let journal: ListeningJournal
    /// «Недавнее» из журнала, свежее первым (до 50); пусто — журнал пуст (Главная покажет недавно добавленные).
    var recentPlays: [RecentPlay] = []
    /// Почему журнал не читается (подписка повторяется сама).
    var recentError: String?
    /// Анализ треков (план 17): по требованию и фоновый догон старых, пока приложение активно.
    let analysis: AnalysisBackfillRunner
    /// Переходы по битам (план 12): анализы и признаки для планировщика и порядка (AppModel+Transitions).
    let transitions: TransitionLibrary
    /// Миксапы (эксперимент): проекты, превью, рендер, стемы.
    let mashups: MashupsModel
    /// «Качество и память» и «Резервные копии» (план 07): перепаковка, снимки базы.
    let storage: StorageModel
    /// «Следить за артистами» (план 20, AppModel+Follow): подписки и полка «Новые релизы».
    let follows: FollowModel
    /// «Итоги» (план 21, AppModel+Stats): откуда начато, поиски, сохранения; отчёты по периодам.
    let stats = StatsBoard()
    /// «Распознать» в «Поиске» и «Распознанное» (AppModel+Shazam).
    let shazam: ShazamModel
    /// «Плейлист дня» (план 22, AppModel+Daily): собирается раз в сутки, новое качается заранее.
    let daily: DailyPlaylist
    /// Предзагрузка по близости к тапу (AppModel+Prefetch): ссылки и на Wi‑Fi файлы того, что включат следующим.
    let prefetch: StreamPrefetch
    /// Страницы исполнителей и альбомов, добытые для предзагрузки (AppModel+Prefetch).
    @ObservationIgnored let prefetchPages = PrefetchPages()
    /// Снимки мест «Популярного» и «Всех треков» исполнителей — стрелки ▲▼ со второго дня (artist-popularity.json).
    @ObservationIgnored let artistPopularity: ArtistPopularityHistory
    /// История треков, выбранных в онлайн-поиске и в поиске по библиотеке («Моё»).
    let searchHistory: SearchHistory
    /// Открыт экран «Плейлиста дня» (его строки — вперёд в предзагрузке).
    var showsDailyScreen = false
    /// Экспорт и импорт библиотеки (план 23, AppModel+Backup).
    let backup = BackupModel()
    /// Сортировка и фильтры списков «Моё» (план 27): выбор по экранам в UserDefaults.
    let sorting = SortMemory()
    /// Вся библиотека — музыка и подкасты (план 26), новые сверху: ✓ сохранённого, очередь и «Сейчас играет»,
    /// поиск скачанного по ключу. Списки и подборки берут `tracks` (музыка) или `podcasts`.
    private(set) var libraryTracks: [LibraryTrack] = []
    /// Музыка библиотеки (план 26: без подкастов), новые сверху: «Треки», радио, волна, перемешать, переходы, текст.
    private(set) var tracks: [LibraryTrack] = []
    /// План 26: подкасты библиотеки, новые сверху («Моё» → «Подкасты»).
    private(set) var podcasts: [LibraryTrack] = []
    /// План 26: продолжение и «прослушано» по id подкаста (AppModel+Podcasts).
    var podcastStates: [String: PodcastState] = [:]
    /// План 26: скорость подкастов, одна на все (музыка — всегда 1×).
    var podcastSpeed: Double = PodcastSpeed.stored()
    /// План 26: когда писать продолжение — по снимкам плеера.
    @ObservationIgnored var podcastProgress = PodcastProgress()
    /// Исполнители библиотеки по алфавиту («Моё» → «Исполнители», поиск).
    private(set) var artists: [LibraryArtist] = []
    /// Альбомы библиотеки, новые сверху.
    private(set) var albums: [LibraryAlbum] = []
    @ObservationIgnored private var libraryTrackBySourceKey: [String: LibraryTrack] = [:]
    @ObservationIgnored private var musicIndexByID: [String: Int] = [:]
    @ObservationIgnored private var librarySnapshotGeneration = 0
    /// Почему библиотека не читается (подписка повторяется сама; первое удачное чтение снимает причину).
    var libraryError: String? { tracksError ?? albumsError }
    private var tracksError: String?
    private var albumsError: String?
    /// Почему не удалился трек (свайп или меню трека).
    private(set) var deleteError: String?
    var tab: AppTab = .mine   // приложение открывается на «Моё» (просьба пользователя 2026-12-08)
    var showsNowPlaying = false
    /// Стек «Поиска»: альбомы и исполнители. Убранная из стека страница гасит свою загрузку.
    var searchPath: [Route] = [] {
        didSet { Self.stopRemoved(from: oldValue, keeping: searchPath) }
    }
    /// Стек «Моё»: альбомы библиотеки, исполнители, альбомы из их страниц.
    var minePath: [Route] = [] {
        didSet { Self.stopRemoved(from: oldValue, keeping: minePath) }
    }
    /// Страницы последних ссылок из поиска: строка «По ссылке» показывает их, тап открывает ту же модель.
    @ObservationIgnored private var linkAlbumRoute: Route?
    @ObservationIgnored private var linkArtistRoute: Route?
    private(set) var linkAlbum: AlbumModel?
    private(set) var linkArtist: ArtistModel?

    /// `store` уже открыт и подметён (`AppBoot.start`).
    init(paths: StoragePaths, store: LibraryStore, restored: RestoreOutcome = .none) {
        let services = AppAssembly.makeSources(paths: paths, store: store)
        let (bytes, source, downloads) = (services.bytes, services.source, services.downloads)
        let (settings, covers, sources) = (services.settings, services.covers, services.stack)
        let streams = sources.streams
        let (player, eq) = AppAssembly.makePlayback(paths: paths, settings: settings, bytes: bytes)
        self.source = source
        self.bytes = bytes
        self.paths = paths
        self.artistPopularity = ArtistPopularityHistory(
            file: paths.applicationSupport.appending(path: "artist-popularity.json"))
        self.searchHistory = SearchHistory(
            file: paths.applicationSupport.appending(path: "search-history.json"))
        self.store = store
        self.downloads = downloads
        self.player = player
        self.eq = eq
        // Ссылки YouTube открывает сам YouTubeSource; поиск и пре-резолв — единые (только строки YouTube);
        // видео — своей группой под песнями (задача 6б).
        let search = SearchModel(source: sources.search, suggester: sources.suggestions, links: source,
                                 prefetcher: sources.search, videos: sources.videos)
        self.search = search
        self.covers = CoverCache(paths: paths)
        self.settings = settings
        let board = SaveBoard(downloads: .router(sources.saver))
        self.board = board
        // План 19: сохранённые строки поиска играют файл — их первый кусок и ссылка не нужны.
        search.isSaved = { [weak board] candidate in board?.isSaved(candidate) ?? false }
        self.listening = Listening(
            // Поток — из источника, который выбрал StreamRouter (YouTube, если у другого не известен поток лучше);
            // ссылку из кэша забывает тот, кто её дал.
            resolve: { candidate in try await streams.resolve(candidate) },
            forget: { candidate in streams.forget(candidate) },
            play: { candidate, stream in
                // Длительность — dur из ссылки (точная: по ней поток и кончается), иначе из поиска.
                let item = StreamItem(id: candidate.id, title: candidate.title, artist: candidate.artist,
                                      album: candidate.album,
                                      durationSeconds: stream.durationSeconds ?? candidate.durationSeconds.map(Double.init),
                                      durationIsExact: stream.durationSeconds != nil,
                                      url: stream.url, artworkURL: candidate.thumbnailURL, bytes: stream.bytes)
                await player.playStream(item)
                return player.failure?.trackID != candidate.id
            },
            // План 19: файл строки YouTube целиком в хранилище байтов (дослушан, скачан радио наперёд) — играет свой
            // движок очередью из одного потока, без resolve: и без сети тоже. «Новый движок» выключен — AVPlayer'у
            // нужна ссылка 140, строка идёт обычным путём.
            stored: { candidate in
                guard candidate.provider == .youtube, player.useLocalEngine,
                      bytes.complete(videoID: candidate.providerID) != nil else { return nil }
                return {
                    _ = await player.play([.stream(StreamRequest(candidate))], startAt: 0)
                    return player.failure?.trackID != candidate.id
                }
            })
        self.sources = sources
        self.importer = ImportModel(importer: ImportQueue(store: store, covers: covers))
        // План 16: ожидающие треки качает та же доска; строка, сохранённая с другого источника, — по псевдониму.
        self.lists = LibraryLists(store: store, board: board,
                                  libraryKey: { candidate in sources.aliases.target(of: candidate.id) ?? candidate.id })
        // План 13: тексты из LRCLIB; запросы — без cookie, User-Agent «Plastinka».
        self.lyrics = LyricsBoard(sources: .live(lrclib: LRCLIB(), store: store))
        self.recognition = RecognitionBoard(dependencies: Self.recognitionDependencies(store: store, covers: covers))
        // План 14: волна YouTube Music; «Продолжать похожим» — из «Настроек», YouTube выключен — честная причина.
        let preferences = sources.preferences
        self.radio = RadioStation(source: source, continueSimilar: { settings[.continueSimilar] },
                                  youtubeEnabled: { preferences.current.isEnabled(.youtube) })
        // План 03: журнал пишет своя очередь вне главного потока; сбой записи — в лог отладки.
        let writer = JournalWriter(store: store, log: { line in DebugLog.appendAsync(line, paths: paths) })
        self.journal = ListeningJournal(write: { writer.send($0) })
        // План 09: после списков — итог доски идёт сначала им, потом очереди.
        let migration = Self.makeYandexImport(store: store, board: board, source: source, sources: sources)
        self.downloadJobs = migration.jobs
        self.yandex = migration.importer
        self.backgroundDownloads = Self.makeBackgroundDownloads(store: store, board: board, jobs: migration.jobs,
                                                                bytes: bytes, source: source)
        let analysisService = AnalysisService(store: store)
        self.analysis = AnalysisBackfillRunner(service: analysisService)
        // План 12: кэш анализов переходов; новое в нём — переходы следующих пересчитываются.
        self.transitions = TransitionLibrary(
            service: analysisService,
            scratchDirectory: FileManager.default.temporaryDirectory.appending(path: "stream-analysis"),
            changed: { Task { @MainActor in player.refreshTransitions() } })
        self.mashups = MashupsModel(store: store, player: player, analysis: analysisService, settings: settings)
        self.storage = StorageModel(paths: paths, store: store, player: player, settings: settings, restored: restored)
        self.follows = Self.makeFollows(store: store, source: source, paths: paths, popularity: artistPopularity)
        self.shazam = Self.makeShazam(store: store, player: player, eq: eq, listening: listening, source: source,
                                      sources: sources)
        self.daily = Self.makeDaily(store: store, source: source, sources: sources)
        self.prefetch = Self.makePrefetch(bytes: bytes, source: source, search: sources.search, paths: paths)
        observeLibrary()
        prefetchNowPlayingCover()
        clearStreamErrorsOnNewQuery()
        observeSourceSettings()
        connectYandexAudio()        // план 29
        connectQueueStreams()
        connectRadio()
        connectTransitions()        // план 12
        connectBackgroundGrace()
        connectJournal()
        connectRecognition()
        connectStats()              // план 21: после распознавания — его onSaved первым
        connectPodcasts()           // план 26: продолжение, скорость, состояния подкастов
        connectSession()            // перезапуск: последний трек на паузе (после подкастов — их продолжение)
        let lists = self.lists
        lists.observe()
        // Ожидающие, оборвавшиеся вместе с приложением, — снова на скачивание (решение 3).
        Task { await lists.resumePending() }
        startDownloadJobs()
        connectBackgroundDownloads()
        startFollowChecks()
        connectDaily()              // план 22
        connectPrefetch()           // 2026-12-08: очередь, Главная, исполнители, открытая страница
        connectAudioSwaps()         // «Скачать из другого источника…»: плеер переходит на новый файл до удаления старого
        connectSquareCovers()       // старые обложки-кадры — в квадрат (разово, в фоне)
    }

    // MARK: - Сохранение и прослушка

    func save(_ candidate: Candidate) {
        board.save(candidate)
    }

    /// Скачан ли трек: уже в библиотеке или только что сохранён (библиотека догонит). Одно правило для всех экранов.
    func isSaved(_ candidate: Candidate) -> Bool {
        board.isSaved(candidate)
    }

    /// Играть библиотеку с позиции index. Недобытый поток отменяется: он не должен перебить выбор.
    /// Своё — станция радио кончается.
    func play(_ tracks: [LibraryTrack], startAt index: Int) {
        listening.cancel()
        leaveRadio()
        let player = self.player
        Task { await player.play(tracks, startAt: index) }
    }

    /// Нажатие на строку кандидата (не на ⤓): скачанный трек (и строка, сохранённая с другого источника) играет
    /// из библиотеки, остальное — потоком из источника, который выбрал StreamRouter.
    func listen(_ candidate: Candidate) {
        leaveRadio()
        if let track = libraryTrackBySourceKey[libraryKey(for: candidate)] {
            // План 26: скачанный подкаст — один, с места остановки; музыка — библиотекой с него.
            if track.isPodcast {
                playPodcast(track)
            } else if let music = musicIndexByID[track.id] {
                play(tracks, startAt: music)
            }
            return
        }
        // Поток прослушки может стать элементом очереди: «Назад» к нему добывает ссылку заново.
        streamCandidates[candidate.id] = candidate
        listening.listen(candidate)
    }

    /// Строка, поток которой сейчас играет: из прослушки или из очереди.
    var playingStreamCandidate: Candidate? {
        guard let info = player.nowPlaying, info.isStream else { return nil }
        if let candidate = listening.current, candidate.id == info.id { return candidate }
        return streamCandidates[info.id]
    }

    // MARK: - Очередь (план 16)

    /// «Играть следующим» / «В конец очереди» для трека библиотеки.
    func queue(_ track: LibraryTrack, _ placement: QueuePlacement) {
        put(.track(track), title: track.title, placement)
    }

    /// То же для строки: скачанная (и сохранённая с другого источника) — файлом, иначе — потоком; ссылка добудется,
    /// когда он станет следующим. saved — трек, найденный страницей альбома (LibraryMatch).
    func queue(_ candidate: Candidate, _ placement: QueuePlacement, saved: LibraryTrack? = nil) {
        if let track = saved ?? libraryTrackBySourceKey[libraryKey(for: candidate)] {
            queue(track, placement)
            return
        }
        streamCandidates[candidate.id] = candidate
        put(.stream(StreamRequest(candidate)), title: candidate.title, placement)
    }

    private func put(_ content: QueueEntry.Content, title: String, _ placement: QueuePlacement) {
        // Ничего не играет — поставленное заиграет: недобытый поток прослушки не должен его перебить.
        if player.isIdle { listening.cancel() }
        let player = self.player
        Task {
            switch placement {
            case .next: await player.playNext(content)
            case .last: await player.enqueue(content)
            }
        }
        notice.show(placement.toast(title))
    }

    /// План 05 (в плане 19): идут сохранения — отсрочка в фоне; кончились — вернуть её системе.
    private func connectBackgroundGrace() {
        let board = self.board
        let grace = BackgroundGrace()
        Task {
            for await busy in Observations({ !board.active.isEmpty }) { grace.update(busy: busy) }
        }
    }

    /// Потоки в очереди плеера берут ссылку тем же путём, что прослушка: тихий выбор источника, кэш пре-резолва.
    /// Причина сбоя — те же слова, что у прослушки.
    private func connectQueueStreams() {
        let streams = sources.streams
        let search = sources.search
        player.streamLinks = StreamLinks(
            resolve: { [weak self] request in
                // Прослушка на своём движке (план 19) — тоже поток очереди: её строка в `listening.current`.
                guard let candidate = self?.streamCandidates[request.id]
                        ?? self?.listening.current.flatMap({ $0.id == request.id ? $0 : nil }) else {
                    throw PlayerError.streamFailed(id: request.id, network: false)
                }
                do {
                    let stream = try await streams.resolve(candidate)
                    return StreamLink(url: stream.url, durationSeconds: stream.durationSeconds,
                                      fromCache: stream.fromCache, bytes: stream.bytes)
                } catch {
                    throw PlayerError.streamUnavailable(id: request.id, reason: ErrorText.stream(error))
                }
            },
            forget: { [weak self] request in
                guard let candidate = self?.streamCandidates[request.id]
                        ?? self?.listening.current.flatMap({ $0.id == request.id ? $0 : nil }) else { return }
                streams.forget(candidate)
            },
            // Свой движок: поток стал следующим за играющим треком — ссылка в кэш заранее, тем же пре-резолвом,
            // что у верхних строк поиска (только YouTube); стык берёт её из кэша.
            prefetch: { [weak self] request in
                guard let candidate = self?.streamCandidates[request.id] else { return }
                await search.prefetchStream(providerID: candidate.providerID)
            })
    }

    /// Удалить трек: сначала из очереди плеера (играл он — следующий, иначе стоп), потом из библиотеки — вне главного потока.
    func delete(trackID: String) {
        deleteError = nil
        // Отметка «готово» от прошлого сохранения больше не правда: трек снова можно скачать.
        if let key = libraryTracks.first(where: { $0.id == trackID })?.sourceKey {
            board.forget(key)
            // Строки, которые вели к этому треку с другого источника, снова можно сохранить.
            for anchor in sources.aliases.anchors(of: key) {
                board.forget(anchor)
                sources.aliases.remove(anchor)
            }
        }
        let player = self.player
        let store = self.store
        Task {
            await player.remove(trackID: trackID)
            do {
                try await Task.detached(priority: .userInitiated) { try store.deleteTrack(id: trackID) }.value
            } catch LibraryError.trackNotFound {
                deleteError = "Этого трека уже нет в библиотеке"
            } catch {
                deleteError = ErrorText.describe(error, failed: "Не удалось удалить трек")
            }
        }
    }

    func clearDeleteError() {
        deleteError = nil
    }

    /// «Информация» трека: всё из библиотеки, без сети.
    func trackDetails(id: String) async throws -> TrackDetails? {
        let store = self.store
        return try await Task.detached(priority: .userInitiated) { try store.trackDetails(id: id) }.value
    }

    /// Ключ библиотеки для строки: свой или тот, под которым её сохранили с другого источника.
    func libraryKey(for candidate: Candidate) -> String {
        sources.aliases.target(of: candidate.id) ?? candidate.id
    }

    /// Долгое нажатие на строке поиска: откуда сохранится и откуда играет (без сети).
    func sourceLines(for candidate: Candidate) -> [String] {
        Formatting.sourceLines(save: sources.picker.knownBest(for: candidate),
                               stream: sources.router.choices(for: candidate).first)
    }

    /// «Источник: …» для «⋯» плеера: у трека библиотеки — откуда он сохранён, у потока — чей поток играет.
    func sourceLine(for info: NowPlayingInfo, track: LibraryTrack?) -> String? {
        if info.isStream {
            guard let candidate = playingStreamCandidate, let provider = sources.streams.provider(of: candidate.id) else {
                return nil
            }
            return Formatting.sourceLine(provider: provider, isStream: true)
        }
        return track.map { Formatting.sourceLine(provider: $0.provider, isStream: false) }
    }

    /// Свои файлы в библиотеку (кнопка «＋» в «Моё», «Открыть в Пластинке»).
    func importFiles(_ urls: [URL]) {
        importer.enqueue(urls)
    }

    // MARK: - Маршруты

    /// Страница альбома поверх текущего стека («Моё» или «Поиск»).
    func openAlbum(_ target: AlbumModel.Target) {
        push(route(.album(AlbumModel(source: source, target: target))))
    }

    /// Страница исполнителя поверх текущего стека.
    func openArtist(_ target: ArtistModel.Target) {
        let model = ArtistModel(artists: source, albums: source, target: target, history: artistPopularity)
        push(route(.artist(model)))
    }

    /// Альбом библиотеки: страница YouTube Music по его browseID (или поиском по названию и исполнителю).
    func openLibraryAlbum(_ album: LibraryAlbum) {
        let model = AlbumModel(source: source,
                               target: .lookup(artist: album.artistName, title: album.title, browseID: album.browseID))
        push(route(.libraryAlbum(album, model)))
    }

    /// Строка корня «Моё» → её экран в стеке «Моё».
    func openMine(_ row: MineRow) {
        tab = .mine
        push(route(.mine(row)))
    }

    /// Плейлист → его экран в стеке «Моё».
    func openPlaylist(_ id: String) {
        tab = .mine
        push(route(.playlist(id)))
    }

    /// Ссылка на альбом в поиске: страница альбома сразу. Та же ссылка ещё раз — та же модель.
    func openLinkAlbum(browseID: String) {
        let target = AlbumModel.Target.browseID(browseID)
        if let linkAlbumRoute, linkAlbum?.target == target {
            push(linkAlbumRoute)
            return
        }
        let model = AlbumModel(source: source, target: target)
        let route = route(.album(model), keepsLoading: true)
        linkAlbumRoute = route
        linkAlbum = model
        push(route)
    }

    /// Ссылка на канал исполнителя: его страница сразу. Та же ссылка ещё раз — та же модель.
    func openLinkArtist(browseID: String) {
        let target = ArtistModel.Target.browseID(browseID, name: nil)
        if let linkArtistRoute, linkArtist?.target == target {
            push(linkArtistRoute)
            return
        }
        let model = ArtistModel(artists: source, albums: source, target: target, history: artistPopularity)
        let route = route(.artist(model), keepsLoading: true)
        linkArtistRoute = route
        linkArtist = model
        push(route)
    }

    /// «Альбом «…»» потока из «⋯» в «Сейчас играет»: закрыть его и показать страницу альбома.
    func showAlbum(artist: String?, title: String, browseID: String?) {
        showsNowPlaying = false
        openAlbum(.lookup(artist: artist, title: title, browseID: browseID))
    }

    /// «Альбом «…»» трека библиотеки: его альбом в «Моё» (работает и без связи); нет такого — поиском по названию.
    func showAlbum(of track: LibraryTrack) {
        showsNowPlaying = false
        if let album = albums.first(where: { $0.id == track.albumID }) {
            tab = .mine
            openLibraryAlbum(album)
        } else if let title = track.albumTitle {
            openAlbum(.lookup(artist: track.artistName, title: title, browseID: nil))
        }
    }

    /// «Исполнитель «…»»: закрыть «Сейчас играет» и показать страницу исполнителя.
    func showArtist(_ target: ArtistModel.Target) {
        showsNowPlaying = false
        openArtist(target)
    }

    private func route(_ screen: Route.Screen, keepsLoading: Bool = false) -> Route {
        Route(screen, keepsLoading: keepsLoading) { [weak self] screen in self?.learn(from: screen) }
    }

    /// В стек текущей вкладки: «Моё» — в его стек, иначе — в «Поиск». Та же страница сверху — второй раз не кладём.
    private func push(_ route: Route) {
        if tab == .mine {
            guard minePath.last.map({ !$0.shows(same: route) }) ?? true else { return }
            minePath.append(route)
        } else {
            tab = .search
            guard searchPath.last.map({ !$0.shows(same: route) }) ?? true else { return }
            searchPath.append(route)
        }
        route.start()
    }

    private static func stopRemoved(from old: [Route], keeping new: [Route]) {
        let kept = Set(new)
        for route in old where !kept.contains(route) { route.stop() }
    }

    /// Страница загрузилась: год и browseID альбомов библиотеки, которых в ней не было.
    private func learn(from screen: Route.Screen) {
        let refs: [AlbumRef]
        switch screen {
        case .album(let model), .libraryAlbum(_, let model):
            guard case .loaded(let details) = model.state else { return }
            var ref = details.ref
            ref.year = ref.year ?? details.year
            ref.artist = ref.artist ?? details.artist
            refs = [ref]
        case .artist(let model):
            guard let page = model.page else { return }
            refs = page.albums + page.singles
        case .mine, .playlist: return
        }
        let notes = MineModel.annotations(for: albums, from: refs)
        guard !notes.isEmpty else { return }
        let store = self.store
        let paths = self.paths
        Task.detached(priority: .utility) {
            for note in notes {
                do {
                    try store.annotateAlbum(id: note.albumID, browseID: note.browseID, year: note.year)
                } catch {
                    // Год и browseID — подсказка, а не данные трека: без них альбом просто без года.
                    DebugLog.append("annotate \(note.albumID) failed: \(error)", paths: paths)
                }
            }
        }
    }

    /// Обложка текущего трека грузится здесь, а не только из вида: мини-плеер живёт в `tabViewBottomAccessory`,
    /// где в iOS 26.0 @State и .task вида ненадёжны (см. CoverCache). Вид лишь читает готовую картинку из кэша.
    /// Она закреплена: ни лимит кэша, ни нехватка памяти, ни уход в фон её не вытесняют.
    private func prefetchNowPlayingCover() {
        let player = self.player
        let covers = self.covers
        Task {
            for await artwork in Observations({ player.nowPlaying.flatMap { Artwork($0.artwork) } }) {
                covers.pin(artwork)
                guard let artwork else { continue }
                await covers.load(artwork, variant: .thumbnail)
                await covers.loadTint(artwork)          // сцена «Сейчас играет» и карточка «Моя волна»
            }
        }
    }

    /// Новый текст в поиске — новые строки: причины «не включился» у прежних больше не показываем.
    private func clearStreamErrorsOnNewQuery() {
        let search = self.search
        let listening = self.listening
        Task {
            for await _ in Observations({ search.query }) {
                listening.clearErrors()
            }
        }
    }

    /// Настройки «Источников» (и вход/Плюс Яндекса) → снимок для фоновых поиска и сохранения; набор сменился — поиск
    /// переспрашивается.
    private func observeSourceSettings() {
        let settings = self.settings
        let yandex = self.yandex
        let box = sources.preferences
        let search = self.search
        Task {
            for await preferences in Observations({ SourcePreferences(settings, yandex: yandex.audioAccess) }) {
                guard preferences != box.current else { continue }
                box.set(preferences)
                await search.submit()
            }
        }
    }

    /// Сбой чтения базы не замораживает «Моё» и ✓ навсегда: ошибка видна, подписка повторяется (1, 2, 5, 10, 30 с),
    /// первое удачное чтение её снимает. Треки и альбомы — две подписки, у каждой своя ошибка.
    private func applyLibrarySnapshot(all: [LibraryTrack], music: [LibraryTrack], podcasts: [LibraryTrack],
                                      artists: [LibraryArtist], sourceKeys: Set<String>,
                                      bySourceKey: [String: LibraryTrack], musicIndex: [String: Int]) {
        libraryTracks = all
        libraryTrackBySourceKey = bySourceKey
        musicIndexByID = musicIndex
        board.savedKeys = sources.aliases.expand(sourceKeys)
        // Заменили обложку играющего или стоящего в очереди трека — «Сейчас играет» и экран блокировки обновляются сразу.
        player.refresh(tracks: all)
        player.refreshPlaybackRate()          // план 26: перевели играющий в подкасты или обратно — скорость сразу
        if music != tracks {
            tracks = music
            lyrics.libraryChanged(music)
            self.artists = artists
            radioLibraryCache = nil
            transitions.warm(music)           // план 12: признаки для порядка перемешанного и радио
        }
        if podcasts != self.podcasts { self.podcasts = podcasts }
    }

    private func observeLibrary() {
        let store = self.store
        Task { [weak self] in
            await RetryingObservation.run({ store.observeTracks() },
                                          onValue: { tracks in
                                              guard let self else { return }
                                              self.librarySnapshotGeneration += 1
                                              let generation = self.librarySnapshotGeneration
                                              Task { [weak self] in
                                                  let prepared = await Task.detached(priority: .userInitiated) {
                                                      let split = PodcastShelf.split(tracks)
                                                      let artists = LibrarySearch.artists(in: split.music)
                                                      var keys = Set<String>()
                                                      keys.reserveCapacity(tracks.count)
                                                      var bySourceKey: [String: LibraryTrack] = [:]
                                                      bySourceKey.reserveCapacity(tracks.count)
                                                      for track in tracks {
                                                          keys.insert(track.sourceKey)
                                                          if bySourceKey[track.sourceKey] == nil {
                                                              bySourceKey[track.sourceKey] = track
                                                          }
                                                      }
                                                      var musicIndex: [String: Int] = [:]
                                                      musicIndex.reserveCapacity(split.music.count)
                                                      for (idx, track) in split.music.enumerated() {
                                                          if musicIndex[track.id] == nil { musicIndex[track.id] = idx }
                                                      }
                                                      return (split.music, split.podcasts, artists, keys, bySourceKey,
                                                              musicIndex)
                                                  }.value
                                                  guard let self, generation == self.librarySnapshotGeneration else { return }
                                                  self.applyLibrarySnapshot(all: tracks, music: prepared.0,
                                                                            podcasts: prepared.1, artists: prepared.2,
                                                                            sourceKeys: prepared.3,
                                                                            bySourceKey: prepared.4,
                                                                            musicIndex: prepared.5)
                                                  self.debugAutoplayIfAsked()
                                              }
                                          },
                                          onError: { error in
                                              self?.tracksError = error.map {
                                                  ErrorText.describe($0, failed: "Библиотека не читается")
                                              }
                                          })
        }
        Task { [weak self] in
            await RetryingObservation.run({ store.observeAlbums() },
                                          onValue: { albums in self?.albums = albums },
                                          onError: { error in
                                              self?.albumsError = error.map {
                                                  ErrorText.describe($0, failed: "Альбомы библиотеки не читаются")
                                              }
                                          })
        }
    }

    #if DEBUG
    @ObservationIgnored private var debugAutoplayDone = false
    #endif

    /// Только Debug: аргумент запуска `-autoplayFirst` играет «Моё» с первого трека, как только библиотека загрузилась.
    /// Нужен, чтобы проверять мини-плеер в симуляторе без нажатий: `xcrun simctl launch <udid> <bundle> -autoplayFirst`.
    private func debugAutoplayIfAsked() {
        #if DEBUG
        guard !debugAutoplayDone, !tracks.isEmpty,
              ProcessInfo.processInfo.arguments.contains("-autoplayFirst") else { return }
        debugAutoplayDone = true
        play(tracks, startAt: 0)
        #endif
    }
}
