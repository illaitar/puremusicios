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
        #expect(navigation.tab == .search)
        #expect(navigation.searchPath.first === searchRoute)

        navigation.searchPath.removeAll()
        #expect(navigation.minePath.first === savedRoute)
    }
}
