import Foundation
import Core

/// YouTube как MusicSource: поиск, подсказки, альбомы и ссылки — YouTube Music (InnerTube, WEB_REMIX); resolve и поток
/// для прослушки — InnerTube `player` клиентом VISIONOS с visitorData поиска, фолбэк — YouTubeKit (только локально).
public struct YouTubeSource: MusicSource, SuggestionSource, StreamingSource, AlbumSource, LinkSource, StreamPrefetcher {
    let searcher: InnerTubeSearch
    let resolver: YouTubeResolver
    /// Ссылки потока по videoId (только память); сеть следит `watchNetwork()`.
    let cache: StreamLinkCache
    /// Строка в журнал о каждом resolve потока для прослушки (время, itag); приложение пишет её в DebugLog.
    let log: (@Sendable (String) -> Void)?
    /// План 19: общее хранилище байтов — первые куски верхних строк поиска; nil — только ссылки.
    let bytes: ByteStore?

    /// Без resolver — быстрый путь с тем же visitorData, что у searcher, и фолбэк YouTubeKit.
    public init(searcher: InnerTubeSearch = InnerTubeSearch(), resolver: YouTubeResolver? = nil,
                cache: StreamLinkCache = StreamLinkCache(), block: YouTubeBlock = YouTubeBlock(), log: (@Sendable (String) -> Void)? = nil,
                bytes: ByteStore? = nil) {
        self.searcher = searcher
        self.resolver = resolver ?? YouTubeResolver(player: InnerTubePlayer(visitor: searcher.visitor), block: block)
        self.cache = cache
        self.log = log
        self.bytes = bytes
    }

    /// Сбрасывать кэш ссылок при смене сети (ссылки привязаны к IP). Зовёт приложение один раз.
    public func watchNetwork() {
        cache.watchNetwork()
    }

    /// Ссылка из кэша не сыграла: забыть, следующий `playableStream` добудет заново.
    public func forgetStream(providerID: String) {
        cache.forget(providerID)
    }

    public var provider: Provider { .youtube }

    /// Пауза фоновой сети к YouTube после бот-проверки (одна на приложение: у источника один resolver).
    public var block: YouTubeBlock { resolver.block }

    public func search(_ query: String) async throws -> [Candidate] {
        try await searcher.songs(query)
    }

    /// Для сохранения; путь (cache/visionos/youtubekit) и причина фолбэка — в самом ResolvedStream, для журнала
    /// загрузок. Ссылка из кэша сначала проверяется по хвосту: в кэше бывают непроверенные ссылки пре-резолва.
    public func resolve(providerID: String) async throws -> ResolvedStream {
        try await resolve(providerID: providerID, allowYouTubeKit: true)
    }

    /// Подготовка фоновой передачи использует кэш и быстрый путь. Сложные случаи остаются обычной очереди.
    public func backgroundBytes(providerID: String) async throws -> ByteSource? {
        try await resolve(providerID: providerID, allowYouTubeKit: false).bytes
    }

    private func resolve(providerID: String, allowYouTubeKit: Bool) async throws -> ResolvedStream {
        if let urls = cache.urls(for: providerID), var stream = YouTubeStreamPicker.pick(from: urls, videoID: providerID) {
            var fresh = true
            if let probe = resolver.probe {
                fresh = [200, 206].contains((try? await probe(stream.url)) ?? 0)
            }
            if fresh {
                stream.resolvePath = .cache
                return stream
            }
            cache.forget(providerID)
        }
        let trace = FallbackTrace()
        let started = ContinuousClock.now
        let resolution: YouTubeResolver.Resolution<ResolvedStream>
        do {
            resolution = try await resolver.saveStream(videoID: providerID, trace: trace, allowYouTubeKit: allowYouTubeKit)
        } catch {
            if !(error is CancellationError) {
                log?(ResolveLog.failed(candidateID: "\(provider.rawValue):\(providerID)", elapsed: .now - started, error: error,
                                       via: .save, fallback: trace.reason))
            }
            throw error
        }
        cache.store(resolution.urls, for: providerID)
        var stream = resolution.value
        stream.resolvePath = resolution.path
        stream.fallbackReason = resolution.fallback
        return stream
    }

    public func suggestions(for prefix: String) async throws -> TrackSuggestions {
        try await searcher.suggestions(for: prefix)
    }

    public func track(videoID: String) async throws -> Candidate? {
        try await searcher.track(videoID: videoID)
    }

    public func albumBrowseID(playlistID: String) async throws -> String? {
        try await searcher.albumBrowseID(playlistID: playlistID)
    }

    /// Поиск с фильтром «Альбомы» по «<артист> <название>», выбор — правило 3 (AlbumMatching.pickAlbum).
    /// Артист неизвестен — nil без сети (поправка 1: одно название слишком часто совпадает с чужим релизом).
    public func findAlbum(artist: String?, title: String) async throws -> AlbumRef? {
        guard let artist = AlbumMatching.known(artist) else { return nil }
        return AlbumMatching.pickAlbum(try await searcher.albums("\(artist) \(title)"), artist: artist, title: title)
    }

    /// Сколько серых треков ищется одновременно (правило 2).
    static let trackSearchWidth = 4

    /// Страница альбома (правило 1) + поиск «Песни» для треков без кандидата (правило 2). Сбой поиска —
    /// ошибка всего альбома: «нет на YouTube» говорим, только когда поиск ответил и подходящего нет.
    /// Трек без артиста (ни своего, ни альбомного) не ищется — сразу «нет на YouTube» (поправка 1).
    public func album(browseID: String) async throws -> AlbumDetails {
        let page = try await searcher.albumPage(browseID: browseID)
        var album = page.details
        let missing = album.tracks.indices.filter {
            album.tracks[$0].candidate == nil && AlbumMatching.trackArtist(album.tracks[$0], in: album) != nil
        }
        guard !missing.isEmpty else { return album }
        let snapshot = album
        let found = try await withThrowingTaskGroup(of: (Int, Candidate?).self) { group in
            var pending = missing[...]
            var found: [(index: Int, candidate: Candidate?)] = []
            func addNext() {
                guard let index = pending.popFirst() else { return }
                let own = page.greyVideoIDs[index]
                group.addTask { (index, try await self.match(snapshot.tracks[index], in: snapshot, excluding: own)) }
            }
            for _ in 0..<Self.trackSearchWidth { addNext() }
            while let result = try await group.next() {
                found.append(result)
                addNext()
            }
            return found
        }
        for (index, candidate) in found {
            album.tracks[index].candidate = candidate
            album.tracks[index].matchedBySearch = candidate != nil
        }
        return album
    }

    /// Предзагрузка (2026-12-08): страница альбома одним запросом — без поиска «серых» треков (правило 2), чтобы
    /// фон не множил запросы к YouTube. Серые остаются без кандидата (тап по ним всё равно пойдёт обычным путём).
    public func albumPage(browseID: String) async throws -> AlbumDetails {
        try await searcher.albumPage(browseID: browseID).details
    }

    /// Правило 2 для одного трека: поиск «<артист трека> <название трека>» (артист трека — свой у сборника, иначе
    /// альбома), лучший по AlbumMatching.bestMatch без своего videoId серой строки (он не играет); кандидат получает
    /// поля альбома (альбом, обложка, browseID) и артиста трека, длительность — найденного видео.
    func match(_ track: AlbumTrack, in album: AlbumDetails, excluding ownVideoID: String? = nil) async throws
        -> Candidate? {
        guard let artist = AlbumMatching.trackArtist(track, in: album) else { return nil }
        let songs = try await searcher.songs("\(artist) \(track.title)")
        guard let song = AlbumMatching.bestMatch(for: track, in: album, among: songs, excluding: ownVideoID) else {
            return nil
        }
        return InnerTubeSearch.albumCandidate(providerID: song.providerID, track: track,
                                              durationSeconds: song.durationSeconds, album: album)
    }

    /// Пре-резолв: свежая ссылка уже в кэше — ничего; иначе только VISIONOS (без проверки хвоста и без YouTubeKit),
    /// ссылки — в кэш. В журнал — «via=visionos-pre»; отмена (сменили текст поиска) не пишется.
    /// Стоит пауза после бот-проверки — молчим: фоновая сеть не должна тревожить уже подозрительный адрес.
    public func prefetchStream(providerID: String) async {
        guard cache.urls(for: providerID) == nil, !block.isBlocked else { return }
        let started = ContinuousClock.now
        let candidateID = "\(provider.rawValue):\(providerID)"
        do {
            let urls = try await resolver.prefetch(videoID: providerID)
            cache.store(urls, for: providerID)
            log?(ResolveLog.ok(candidateID: candidateID, elapsed: .now - started, itag: YouTubeStreamPicker.playableItag,
                               via: .visionosPre))
        } catch {
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
            if !cancelled {
                log?(ResolveLog.failed(candidateID: candidateID, elapsed: .now - started, error: error, via: .visionosPre))
            }
        }
    }

    /// Предзагрузка (2026-12-08): свежая ссылка из кэша — без сети; nil — в кэше нет, протухла или нет AAC.
    /// Тот же поток, что потом отдаст `playableStream` тапу (`fromCache`).
    public func cachedStream(providerID: String) -> PlayableStream? {
        guard let urls = cache.urls(for: providerID),
              var stream = try? YouTubeStreamPicker.playable(from: urls, videoID: providerID) else { return nil }
        stream.fromCache = true
        return stream
    }

    /// План 19: ссылка (пре-резолв выше), затем первый кусок 64 КБ Opus — клиент хранилища с пределом: второй
    /// раз и для уже скачанного — без сети. Отмена (новый запрос) закрывает клиента, скачанное остаётся.
    public func prefetchHead(providerID: String) async {
        await prefetchStream(providerID: providerID)
        guard let bytes, !Task.isCancelled, let urls = cache.urls(for: providerID),
              let source = YouTubeStreamPicker.byteSource(from: urls, videoID: providerID) else { return }
        let entry = bytes.entry(source.key)
        let head = 0..<min(ByteStore.headBytes, source.link.contentLength)
        guard !entry.contains(head) else { return }
        let handle = entry.open(source, priority: .prefetch, limit: ByteStore.headBytes)
        defer { handle.close() }
        try? await entry.wait(for: head)
    }

    /// Время resolve уходит в log: успех — с itag и путём, сбой — с причиной; отмена (нажали другое) не пишется.
    /// Свежие ссылки из кэша — сразу, без сети (`fromCache`).
    public func playableStream(providerID: String) async throws -> PlayableStream {
        let started = ContinuousClock.now
        let candidateID = "\(provider.rawValue):\(providerID)"
        if let urls = cache.urls(for: providerID), var stream = try? YouTubeStreamPicker.playable(from: urls, videoID: providerID) {
            stream.fromCache = true
            log?(ResolveLog.ok(candidateID: candidateID, elapsed: .now - started, itag: YouTubeStreamPicker.playableItag,
                               via: .stream, path: .cache))
            return stream
        }
        let trace = FallbackTrace()
        do {
            let resolution = try await resolver.playable(videoID: providerID, trace: trace)
            cache.store(resolution.urls, for: providerID)
            log?(ResolveLog.ok(candidateID: candidateID, elapsed: .now - started, itag: YouTubeStreamPicker.playableItag,
                               via: .stream, path: resolution.path, fallback: resolution.fallback))
            return resolution.value
        } catch {
            if !(error is CancellationError) {
                log?(ResolveLog.failed(candidateID: candidateID, elapsed: .now - started, error: error, via: .stream,
                                       fallback: trace.reason))
            }
            throw error
        }
    }
}
