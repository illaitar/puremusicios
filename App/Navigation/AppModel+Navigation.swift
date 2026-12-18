import Core
import Library
import Presentation
import Sourcing

extension AppModel {
    // MARK: - Маршруты

    /// Страница альбома поверх текущего стека («Моё» или «Поиск»).
    func openAlbum(_ target: AlbumModel.Target) {
        navigation.push(route(.album(AlbumModel(source: source, target: target))))
    }

    /// Страница исполнителя поверх текущего стека.
    func openArtist(_ target: ArtistModel.Target) {
        let model = ArtistModel(
            artists: source, albums: source, target: target, history: artistPopularity)
        navigation.push(route(.artist(model)))
    }

    /// Альбом библиотеки: страница YouTube Music по его browseID (или поиском по названию и исполнителю).
    func openLibraryAlbum(_ album: LibraryAlbum) {
        let model = AlbumModel(
            source: source,
            target: .lookup(artist: album.artistName, title: album.title, browseID: album.browseID))
        navigation.push(route(.libraryAlbum(album, model)))
    }

    /// Строка корня «Моё» → её экран в стеке «Моё».
    func openMine(_ row: MineRow) {
        navigation.tab = .mine
        navigation.push(route(.mine(row)))
    }

    /// Плейлист → его экран в стеке «Моё».
    func openPlaylist(_ id: String) {
        navigation.tab = .mine
        navigation.push(route(.playlist(id)))
    }

    /// Ссылка на альбом в поиске: страница альбома сразу. Та же ссылка ещё раз — та же модель.
    func openLinkAlbum(browseID: String) {
        let target = AlbumModel.Target.browseID(browseID)
        if let linkAlbumRoute = navigation.linkAlbumRoute, navigation.linkAlbum?.target == target {
            navigation.push(linkAlbumRoute)
            return
        }
        let model = AlbumModel(source: source, target: target)
        let route = route(.album(model), keepsLoading: true)
        navigation.linkAlbumRoute = route
        navigation.push(route)
    }

    /// Ссылка на канал исполнителя: его страница сразу. Та же ссылка ещё раз — та же модель.
    func openLinkArtist(browseID: String) {
        let target = ArtistModel.Target.browseID(browseID, name: nil)
        if let linkArtistRoute = navigation.linkArtistRoute, navigation.linkArtist?.target == target
        {
            navigation.push(linkArtistRoute)
            return
        }
        let model = ArtistModel(
            artists: source, albums: source, target: target, history: artistPopularity)
        let route = route(.artist(model), keepsLoading: true)
        navigation.linkArtistRoute = route
        navigation.push(route)
    }

    /// «Альбом «…»» потока из «⋯» в «Сейчас играет»: закрыть его и показать страницу альбома.
    func showAlbum(artist: String?, title: String, browseID: String?) {
        navigation.showsNowPlaying = false
        openAlbum(.lookup(artist: artist, title: title, browseID: browseID))
    }

    /// «Альбом «…»» трека библиотеки: его альбом в «Моё» (работает и без связи); нет такого — поиском по названию.
    func showAlbum(of track: LibraryTrack) {
        navigation.showsNowPlaying = false
        if let album = albums.first(where: { $0.id == track.albumID }) {
            navigation.tab = .mine
            openLibraryAlbum(album)
        } else if let title = track.albumTitle {
            openAlbum(.lookup(artist: track.artistName, title: title, browseID: nil))
        }
    }

    /// «Исполнитель «…»»: закрыть «Сейчас играет» и показать страницу исполнителя.
    func showArtist(_ target: ArtistModel.Target) {
        navigation.showsNowPlaying = false
        openArtist(target)
    }

    private func route(_ screen: Route.Screen, keepsLoading: Bool = false) -> Route {
        Route(screen, keepsLoading: keepsLoading) { [weak self] screen in self?.learn(from: screen)
        }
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
                    try store.annotateAlbum(
                        id: note.albumID, browseID: note.browseID, year: note.year)
                } catch {
                    // Год и browseID — подсказка, а не данные трека: без них альбом просто без года.
                    DebugLog.append("annotate \(note.albumID) failed: \(error)", paths: paths)
                }
            }
        }
    }
}
