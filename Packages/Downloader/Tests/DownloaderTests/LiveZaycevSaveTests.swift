import Core
import Foundation
import Library
import Recognizer
import Sourcing
import Testing

@testable import Downloader

@Suite(.enabled(if: ProcessInfo.processInfo.environment["PLASTINKA_ZAYCEV_DOWNLOAD_LIVE"] == "1"))
struct LiveZaycevSaveTests {
    @Test func aGuestDownloadPacksTheFullTrackAndRecordsItsSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "zaycev-save-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(root: root)
        let store = try LibraryStore(paths: paths)
        let source = ZaycevSource()
        let book = OfferBook()
        let preferences = SourcePreferencesBox(SourcePreferences(priority: [.zaycev, .youtube]))
        let picker = SourcePicker(sources: [source], preferences: preferences, book: book)
        let queue = DownloadQueue(
            source: source, store: store, covers: CoverStore(paths: paths), step: .transparent)
        let alias = SourceAliases(file: root.appending(path: "aliases.json"))
        let router = SaveRouter(
            queues: [.zaycev: queue], picker: picker, aliases: alias, store: store,
            youtubeBlocked: { true })
        let candidate = Candidate(
            provider: .youtube, providerID: "radio-test-row", title: "Моя игра", artist: "Баста",
            album: nil, durationSeconds: 270, thumbnailURL: nil)

        let states = await collectRouted(
            await router.save(candidate, group: SaveRouter.backgroundGroup))
        let track = try #require(
            try store.allTracks().first, "Последнее состояние: \(String(describing: states.last))")
        #expect(states.last == RoutedState(state: .done(trackID: track.id), provider: .zaycev))
        #expect(track.provider == .zaycev)
        #expect(track.providerID == "6717082")
        #expect(track.codec == .opus)
        #expect(abs(track.durationMs - 270_000) < 4_000)
        #expect(
            FileManager.default.fileExists(
                atPath: paths.url(forRelativePath: track.fileRelativePath).path))
        #expect(alias.target(of: candidate.id) == track.sourceKey)
    }
}
