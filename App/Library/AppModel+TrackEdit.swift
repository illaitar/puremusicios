import Foundation
import Core
import Library
import Presentation
import Sourcing

/// «Информация» → «Изменить»: правка трека руками поверх данных источника (v16 `track_edit`) и подсказки поля
/// «Исполнитель» — библиотека и каталоги включённых в «Источниках» источников. Всё, что видно после сохранения
/// («Сейчас играет», экран блокировки, «Моё», поиск, страницы), обновляет подписка на библиотеку.
extension AppModel {
    /// Что у трека сейчас и что сказал источник; nil — трека нет или он ещё ждёт загрузки.
    func trackEditState(id: String) async throws -> TrackEditState? {
        let store = self.store
        return try await Task.detached(priority: .userInitiated) { try store.trackEditState(id: id) }.value
    }

    /// «Сохранить»: поля поверх источника; альбом библиотеки (свой или из подсказки); новое написание исполнителей.
    func saveTrackEdit(id: String, _ request: TrackEditModel.Request) async throws {
        let store = self.store
        try await Task.detached(priority: .userInitiated) {
            try store.editTrack(id: id, to: request.identity, albumID: request.albumID, respelling: request.respelling)
        }.value
    }

    /// «Вернуть исходные данные»: правка снята, у трека снова то, что сказал источник.
    func restoreTrackSource(id: String) async throws {
        let store = self.store
        try await Task.detached(priority: .userInitiated) { try store.restoreSourceMetadata(trackID: id) }.value
    }

    func trackEditModel(state: TrackEditState) -> TrackEditModel {
        let id = state.trackID
        return TrackEditModel(state: state, artists: artists, dependencies: .init(
            save: { [weak self] request in
                guard let self else { return }
                try await self.saveTrackEdit(id: id, request)
            },
            restore: { [weak self] in
                guard let self else { return }
                try await self.restoreTrackSource(id: id)
            }))
    }

    /// Подсказки исполнителей для формы правки: библиотека сразу, каталоги — после паузы ввода.
    func artistSuggestions() -> ArtistSuggestions {
        let catalog = artistCatalog()
        return ArtistSuggestions(artists: artists) { query in await catalog.search(query) }
    }

    /// Каталоги исполнителей — те, что включены в «Источниках» в момент запроса: YouTube Music, Яндекс Музыка (при
    /// входе; поиск — без токена, как поиск треков), SoundCloud (ключ веб-клиента, как у поиска). Без cookie и личных
    /// данных — как поиск этих источников.
    func artistCatalog() -> ArtistCatalog {
        let preferences = sources.preferences
        let youtube = source
        let yandex = sources.offerSources.lazy.compactMap { $0 as? YandexSource }.first
        let soundcloud = sources.offerSources.lazy.compactMap { $0 as? SoundCloudSource }.first
        return ArtistCatalog {
            let current = preferences.current
            var list: [ArtistCatalog.Source] = []
            if current.isEnabled(.youtube) {
                list.append(.init(provider: .youtube) { try await youtube.searchArtists($0) })
            }
            if let yandex, current.isEnabled(.yandex), current.yandex != .signedOut {
                list.append(.init(provider: .yandex) { try await yandex.searchArtists($0) })
            }
            if let soundcloud, current.isEnabled(.soundcloud) {
                list.append(.init(provider: .soundcloud) { try await soundcloud.searchArtists($0) })
            }
            return list
        }
    }
}
