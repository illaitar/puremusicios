import Presentation
import Sourcing
import Testing

@testable import Plastinka

@MainActor
struct AppNavigationTests {
    @Test func repeatedDestinationKeepsTheOriginalRoute() {
        let navigation = AppNavigation()
        let original = Route(.playlist("favorites")) { _ in }
        navigation.push(original)
        navigation.push(Route(.playlist("favorites")) { _ in })

        #expect(navigation.minePath.count == 1)
        #expect(navigation.minePath.first === original)
    }

    @Test func eachTabKeepsItsOwnStack() {
        let navigation = AppNavigation()
        let savedRoute = Route(.playlist("favorites")) { _ in }
        navigation.push(savedRoute)

        navigation.tab = .home
        let searchRoute = Route(.playlist("results")) { _ in }
        navigation.push(searchRoute)
        navigation.push(Route(.playlist("results")) { _ in })
        #expect(navigation.tab == .search)
        #expect(navigation.searchPath.count == 1)
        #expect(navigation.searchPath.first === searchRoute)

        navigation.searchPath.removeAll()
        #expect(navigation.minePath.first === savedRoute)
    }

    @Test func linkRowsReadTheModelsAlreadyOwnedByTheirRoutes() {
        let navigation = AppNavigation()
        #expect(navigation.linkAlbum == nil)
        #expect(navigation.linkArtist == nil)

        let source = YouTubeSource()
        let album = AlbumModel(source: source, target: .browseID("album"))
        let artist = ArtistModel(
            artists: source, albums: source, target: .browseID("artist", name: nil))
        navigation.linkAlbumRoute = Route(.album(album), keepsLoading: true) { _ in }
        navigation.linkArtistRoute = Route(.artist(artist), keepsLoading: true) { _ in }

        #expect(navigation.linkAlbum === album)
        #expect(navigation.linkArtist === artist)
    }
}
