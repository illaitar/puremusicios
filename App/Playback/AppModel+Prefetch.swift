import Core
import Foundation
import Library
import Player
import Presentation
import Sourcing

/// Предзагрузка (решение пользователя 2026-12-08): то, что скорее всего включат следующим, заранее получает ссылку,
/// а на Wi‑Fi — ещё и файл целиком (`StreamPrefetch`: общее хранилище байтов, не больше 1 ГБ). Тап по такому треку
/// играет сразу с диска; ♥ и «Сохранить» берут те же байты, если сохранение идёт с YouTube.
///
/// Полосы — по тому, как скоро трек увидят или включат:
/// 1. открытая страница (исполнитель, альбом, «Плейлист дня») — переход переставляет её вперёд;
/// 2. следующие потоки очереди;
/// 3. Главная сверху вниз: новое «Плейлиста дня» по порядку строк, потоки «Недавнего»;
/// 4. «Популярное» трёх самых слушаемых исполнителей (по карточке «Итогов»), первые места — первыми; страница
///    заодно даёт снимок мест «Популярного» для стрелок ▲▼ (`ArtistPopularityHistory`);
/// 5. первые треки «Новых релизов».
///
/// Всё, что предзагрузка просит у YouTube и YouTube Music (ссылки, файлы, страницы исполнителей и альбомов), идёт
/// через один `PrefetchPacer`: по одному, пауза, предел в час. Ссылки — только лёгким путём (VISIONOS, без YouTubeKit),
/// в тот же кэш, из которого их потом возьмёт тап. Строка, у которой известен источник лучше YouTube, предзагрузку
/// не получает (`MultiSourceSearch.prefetchStream`): тап сыграет её своим путём.
///
/// В `AppModel.swift` — свойства `prefetch`, `prefetchPages`, `showsDailyScreen` и вызов `connectPrefetch()`.
extension AppModel {
    /// Сколько самых слушаемых исполнителей и сколько их треков из «Популярного».
    static let prefetchArtists = 3
    static let prefetchArtistTracks = 5
    /// «Новые релизы»: сколько релизов и сколько первых треков у каждого.
    static let prefetchReleases = 4
    static let prefetchReleaseTracks = 2
    /// «Недавнее» на Главной: сколько потоков.
    static let prefetchRecent = 6
    /// Полосы исполнителей и релизов ждут столько после запуска: сначала — то, что на экране.
    static let prefetchFeedDelay: Duration = .seconds(20)

    /// Предзагрузка приложения: хранилище байтов, ссылки через кэш YouTube, список скачанного — рядом с кэшем.
    static func makePrefetch(
        bytes: ByteStore, source: YouTubeSource, search: MultiSourceSearch,
        paths: StoragePaths
    ) -> StreamPrefetch {
        let links = PrefetchLinks(
            resolve: { request in
                guard let videoID = youtubeVideoID(request.id),
                    search.shouldPrefetchYouTube(providerID: videoID)
                else { return nil }
                // Пауза после бот-проверки, YouTube выключен, у строки источник лучше — молчит и ничего не кладёт.
                await search.prefetchStream(providerID: videoID)
                return source.cachedStream(providerID: videoID).map(StreamLink.init(cached:))
            },
            cached: { request in
                guard let videoID = youtubeVideoID(request.id),
                    search.shouldPrefetchYouTube(providerID: videoID)
                else { return nil }
                return source.cachedStream(providerID: videoID).map(StreamLink.init(cached:))
            },
            forget: { request in
                if let videoID = youtubeVideoID(request.id) {
                    source.forgetStream(providerID: videoID)
                }
            })
        return StreamPrefetch(
            store: bytes, links: links,
            ledgerURL: paths.caches.appending(path: "prefetch-ledger.json"),
            held: { source.block.isBlocked })
    }

    /// Условия и полосы. После `connectQueueStreams` и `connectDaily`.
    func connectPrefetch() {
        let prefetch = self.prefetch
        let player = self.player
        let settings = self.settings
        let board = self.board
        let jobs = self.downloadJobs
        let listening = self.listening
        let environment = PrefetchEnvironment()
        // Условия: сеть, энергия, экран; пользователь качает сам или стартует звук — не мешать.
        Task {
            for await conditions in Observations({
                PrefetchConditions(
                    network: environment.network, lowPower: environment.lowPower,
                    active: environment.active,
                    busy: !board.active.isEmpty || jobs.counts.active > 0 || player.isLoadingStream
                        || listening.pending != nil,
                    keepsBytes: settings[.localEngine])
            }) {
                prefetch.conditions = conditions
            }
        }
        // 2. Очередь: потоки после текущего.
        Task {
            for await window in Observations({
                StreamPrefetch.window(queue: player.queue, after: player.currentIndex)
            }) {
                prefetch.update(.queue, window)
            }
        }
        // 1. Открытая страница.
        Task { [weak self] in
            for await requests in Observations({ [weak self] in self?.focusPrefetch ?? [] }) {
                prefetch.update(.focus, requests)
            }
        }
        // 3. Главная.
        Task { [weak self] in
            for await requests in Observations({ [weak self] in self?.homePrefetch ?? [] }) {
                prefetch.update(.home, requests)
            }
        }
        // 4–5. Исполнители и релизы: страницы — тоже запросы к YouTube Music, только когда предзагрузке можно в сеть.
        Task { [weak self] in
            try? await Task.sleep(for: Self.prefetchFeedDelay)
            var last: [String]?
            for await (names, allowed) in Observations({ [weak self] () -> ([String], Bool) in
                (self?.topArtistNames ?? [], environment.allowsNetwork)
            }) {
                guard let self else { return }
                guard allowed, names != last else { continue }
                last = names
                prefetch.update(.artists, await self.popularOfTopArtists(names))
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: Self.prefetchFeedDelay * 2)
            var last: [String]?
            for await (ids, allowed) in Observations({ [weak self] () -> ([String], Bool) in
                (
                    self?.follows.shelf.prefix(Self.prefetchReleases).map(\.browseID) ?? [],
                    environment.allowsNetwork
                )
            }) {
                guard let self else { return }
                guard allowed, ids != last else { continue }
                last = ids
                prefetch.update(.rest, await self.firstTracksOfReleases(ids))
            }
        }
    }

    // MARK: - Полосы

    /// Страница сверху стека текущей вкладки (или открытый «Плейлист дня»): её нескачанные строки по порядку.
    var focusPrefetch: [StreamRequest] {
        var candidates: [Candidate] = []
        let top: Route? =
            switch navigation.tab {
            case .search: navigation.searchPath.last
            case .mine: navigation.minePath.last
            case .home, .settings: nil
            }
        switch top?.screen {
        case .artist(let model):
            candidates = model.page?.topTracks ?? []
        case .album(let model), .libraryAlbum(_, let model):
            if case .loaded(let details) = model.state {
                candidates = details.tracks.compactMap(\.candidate)
            }
        case .mine, .playlist, nil:
            break
        }
        if navigation.tab == .home, showsDailyScreen { candidates = dailyStreams }
        return candidates.filter { $0.provider == .youtube && !isSaved($0) }.map(StreamRequest.init)
    }

    /// Главная сверху вниз: новое «Плейлиста дня» по порядку строк, потом потоки «Недавнего».
    var homePrefetch: [StreamRequest] {
        let recent = recentPlays.compactMap { recent -> Candidate? in
            guard case .stream(let stream) = recent.item else { return nil }
            return JournalCandidates.candidate(for: stream)
        }
        return (dailyStreams + recent.prefix(Self.prefetchRecent)).filter {
            $0.provider == .youtube && !isSaved($0)
        }
        .map(StreamRequest.init)
    }

    /// Новое «Плейлиста дня» — строки по порядку (уже скачанное играет файлом и в предзагрузке не нуждается).
    private var dailyStreams: [Candidate] {
        daily.today?.items.compactMap { item in
            if case .stream(let candidate) = item.content { candidate } else { nil }
        } ?? []
    }

    /// Самые слушаемые исполнители карточки «Итогов» (эта неделя, иначе прошлая, иначе месяц).
    private var topArtistNames: [String] {
        Array((stats.home?.topArtists ?? []).prefix(Self.prefetchArtists).map(\.title))
    }

    /// «Популярное» исполнителей: №1 каждого, потом №2… — нескачанное.
    private func popularOfTopArtists(_ names: [String]) async -> [StreamRequest] {
        var lists: [[Candidate]] = []
        for name in names {
            guard let page = await prefetchArtistPage(name) else { continue }
            lists.append(
                Array(
                    page.topTracks.filter { $0.provider == .youtube && !isSaved($0) }
                        .prefix(Self.prefetchArtistTracks)))
        }
        var out: [StreamRequest] = []
        for rank in 0..<Self.prefetchArtistTracks {
            for list in lists where rank < list.count { out.append(StreamRequest(list[rank])) }
        }
        return out
    }

    /// Первые треки «Новых релизов» — по порядку полки.
    private func firstTracksOfReleases(_ browseIDs: [String]) async -> [StreamRequest] {
        var out: [StreamRequest] = []
        for browseID in browseIDs {
            guard let album = await prefetchAlbum(browseID) else { continue }
            out += album.tracks.compactMap(\.candidate).filter {
                $0.provider == .youtube && !isSaved($0)
            }
            .prefix(Self.prefetchReleaseTracks).map(StreamRequest.init)
        }
        return out
    }

    /// Страница исполнителя: из памяти, иначе через пейсер — канал по browseID библиотеки, без него — поиск по имени.
    /// Не вышло (сеть, час исчерпан) — без неё: полоса просто короче.
    private func prefetchArtistPage(_ name: String) async -> ArtistPage? {
        if let page = prefetchPages.artist(name) { return page }
        let key = LibrarySearch.normalized(name)
        let known = artists.first { LibrarySearch.normalized($0.name) == key }?.browseID
        let pacer = prefetch.pacer
        let source = self.source
        do {
            var browseID = known
            if browseID == nil {
                guard let found = try await pacer.run({ try await source.findArtist(name: name) }),
                    let found
                else {
                    return nil
                }
                browseID = found.browseID
            }
            guard let browseID else { return nil }
            // Канал с «Ещё» альбомов — до трёх запросов: столько и считаем.
            guard
                let page = try await pacer.run(
                    cost: 3, { try await source.artist(browseID: browseID) })
            else {
                return nil
            }
            prefetchPages.keep(artist: page, for: name)
            // Снимок «Популярного» (раз в день): со страницы, открытой завтра, у его строк будут стрелки ▲▼.
            artistPopularity.record(.top(of: page, at: Date()), list: .top, artist: page.browseID)
            return page
        } catch {
            return nil
        }
    }

    /// Страница альбома одним запросом (без поиска «серых»): из памяти, иначе через пейсер.
    private func prefetchAlbum(_ browseID: String) async -> AlbumDetails? {
        if let album = prefetchPages.album(browseID) { return album }
        let source = self.source
        guard
            let album = try? await prefetch.pacer.run({
                try await source.albumPage(browseID: browseID)
            })
        else {
            return nil
        }
        prefetchPages.keep(album: album, for: browseID)
        return album
    }
}

/// Страницы исполнителей и альбомов, добытые для предзагрузки: живут `ttl`, чтобы каждая новая карточка «Итогов» не
/// ходила в сеть заново.
@MainActor
final class PrefetchPages {
    static let ttl: TimeInterval = 6 * 3_600
    private var artists: [String: (page: ArtistPage, at: Date)] = [:]
    private var albums: [String: (album: AlbumDetails, at: Date)] = [:]

    func artist(_ name: String) -> ArtistPage? {
        artists[name].flatMap { Date().timeIntervalSince($0.at) < Self.ttl ? $0.page : nil }
    }

    func album(_ browseID: String) -> AlbumDetails? {
        albums[browseID].flatMap { Date().timeIntervalSince($0.at) < Self.ttl ? $0.album : nil }
    }

    func keep(artist page: ArtistPage, for name: String) { artists[name] = (page, Date()) }
    func keep(album: AlbumDetails, for browseID: String) { albums[browseID] = (album, Date()) }
}

extension StreamLink {
    /// Ссылка из кэша YouTube — тем же видом, что отдаёт очереди `connectQueueStreams`.
    fileprivate init(cached stream: PlayableStream) {
        self.init(
            url: stream.url, durationSeconds: stream.durationSeconds, fromCache: true,
            bytes: stream.bytes)
    }
}
