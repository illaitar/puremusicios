import Observation
import Presentation

/// Вкладки корня: нужны, чтобы «Альбом» из «Сейчас играет» переключал на «Поиск».
enum AppTab: Hashable {
    case home, search, mine, settings
}

@MainActor @Observable
final class AppNavigation {
    var tab: AppTab = .mine  // приложение открывается на «Моё» (просьба пользователя 2026-12-08)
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
    var linkAlbumRoute: Route?
    var linkArtistRoute: Route?

    var linkAlbum: AlbumModel? {
        guard case .album(let model)? = linkAlbumRoute?.screen else { return nil }
        return model
    }

    var linkArtist: ArtistModel? {
        guard case .artist(let model)? = linkArtistRoute?.screen else { return nil }
        return model
    }

    /// В стек текущей вкладки: «Моё» — в его стек, иначе — в «Поиск». Та же страница сверху — второй раз не кладём.
    func push(_ route: Route) {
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
}
