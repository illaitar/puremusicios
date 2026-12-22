import Foundation
import Core
import Library
import Presentation
import Recognizer
import Sourcing

/// План 20: «Следить за артистами». Здесь — сборка, запуск проверки и переходы; в `AppModel.swift` только свойство
/// `follows` и два вызова.
extension AppModel {
    /// Страница исполнителя YouTube Music и даты Deezer (без cookie, User-Agent «Plastinka»); сбои — в лог отладки.
    /// Загруженная проверкой страница заодно даёт снимок мест «Популярного» (раз в день) — для стрелок ▲▼.
    static func makeFollows(store: LibraryStore, source: YouTubeSource, paths: StoragePaths,
                            popularity: ArtistPopularityHistory) -> FollowModel {
        var sources = FollowModel.Sources.live(source: source, log: { line in DebugLog.appendAsync(line, paths: paths) })
        let artist = sources.artist
        sources.artist = { browseID in
            let page = try await artist(browseID)
            popularity.record(.top(of: page, at: Date()), list: .top, artist: page.browseID)
            return page
        }
        return FollowModel(store: store, sources: sources)
    }

    /// Запуск: подписки и полка, потом проверка (проверенные меньше 6 часов назад пропускаются). После каждой
    /// проверки — уведомление о новых (если разрешено) и заявка фоновой проверки «plastinka.releases».
    func startFollowChecks() {
        let follows = self.follows
        let settings = self.settings
        follows.onChecked = { [weak follows] _ in
            guard let follows else { return }
            await ReleaseNotifier.shared.announce(follows, settings: settings)
            ReleasesBackground.schedule(follows.followed)
        }
        Task(priority: .utility) { await follows.check(force: false) }
    }

    /// Проверка релизов: «потянуть вниз» (force) и фоновая задача.
    @discardableResult
    func checkReleases(force: Bool) async -> FollowModel.Report {
        await follows.check(force: force)
    }

    /// «Следить» на странице исполнителя: подписка сразу, первая проверка — в фоне. Первый раз — вопрос iOS о
    /// разрешении уведомлений (не при запуске).
    func follow(browseID: String?, name: String) async {
        await follows.follow(browseID: browseID, name: name)
        await ReleaseNotifier.shared.askIfNeeded()
    }

    /// «Следить за всеми» на экране «Исполнители из Яндекса». Сколько добавлено.
    @discardableResult
    func followAll(names: [String]) async -> Int {
        let added = await follows.followAll(names: names)
        await ReleaseNotifier.shared.askIfNeeded()
        return added
    }

    /// Тап по релизу полки: наша страница альбома (играется, сохраняется), метка «новое» снимается.
    func openNewRelease(_ release: ShelfRelease) {
        openAlbum(.ref(AlbumRef(release)))
        let follows = self.follows
        Task { await follows.markOpened(browseID: release.browseID) }
    }
}

extension AlbumRef {
    /// Релиз полки «Новые релизы» обратно в ссылку на альбом YouTube Music.
    init(_ release: ShelfRelease) {
        self.init(browseID: release.browseID, title: release.title, artist: release.artist, year: release.year,
                  kind: AlbumKind(rawValue: release.kind) ?? .album, thumbnailURL: release.thumbnailURL)
    }
}
