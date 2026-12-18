import Core
import Foundation
import Library
import Player
import Presentation
import Settings
import Sourcing
import Synchronization
import Testing

@testable import Plastinka

@MainActor
struct WaveSourcePriorityTests {
    @Test func aSkippedRecommendationDoesNotLeaveAnErrorOnTheNextTrack() {
        let error = PlayerError.streamUnavailable(id: "youtube:previous", reason: "YouTube недоступен")
        #expect(error.caption(for: "youtube:next") == nil)
        #expect(error.caption(for: "youtube:previous") == error.message)
        #expect(error.caption(for: nil) == error.message)
    }

    @Test func firstAndRefilledRecommendationsUseTheCurrentSourceOrder() async throws {
        let station = makeStation()
        let first = try recommendations(await station.start(Self.seed))
        let next = try recommendations(await station.refill(after: "end-of-first-page"))
        let paths = temporaryPaths()
        let app = AppModel(paths: paths, store: try LibraryStore(paths: paths))
        let prefs = app.sources.preferences
        let originalOrder = app.settings[.sourcePriorityOrder]
        defer { app.settings[.sourcePriorityOrder] = originalOrder }
        try await setPriority([.soundcloud, .youtube], in: app)
        let trace = SourceTrace()
        let routes = makeRoutes(preferences: prefs, trace: trace)
        let links = try #require(app.player.streamLinks)

        let contents = app.queueContents(for: first + next)
        let requests = contents.compactMap { content -> StreamRequest? in
            guard case .stream(let request) = content else { return nil }
            return request
        }
        #expect(requests.map(\.id) == ["youtube:first", "youtube:next"])
        #expect(trace.events.withLock { $0 }.isEmpty)

        for request in requests {
            let recommendation = try #require(app.streamCandidates[request.id])
            #expect(links.youtubeCache(request) == .fallback)
            #expect(links.deferUntilStart(request))
            #expect(try await routes.resolveRoute(recommendation).provider == .soundcloud)
            #expect(routes.provider(of: request.id) == .soundcloud)
        }
        #expect(
            trace.events.withLock { $0 } == [
                "lookup:first", "play:sc-first", "lookup:next", "play:sc-next",
            ])

        try await setPriority([.youtube, .soundcloud], in: app)
        let request = try #require(requests.last)
        #expect(links.youtubeCache(request) == .first)
        #expect(!links.deferUntilStart(request))
        let recommendation = try #require(app.streamCandidates[request.id])
        #expect(try await routes.resolveRoute(recommendation).provider == .youtube)
        #expect(routes.provider(of: request.id) == .youtube)
        #expect(trace.events.withLock { $0.last } == "play:next")
    }

    @Test(arguments: [SoundCloudReply.noMatch, .unavailable, .cancelled])
    func fallbackDependsOnWhySoundCloudCouldNotPlay(reply: SoundCloudReply) async throws {
        let station = makeStation()
        let candidates = try recommendations(await station.start(Self.seed))
        let recommendation = try #require(candidates.first)
        // Яндекс выше SoundCloud, но аккаунт без Плюса исключает его из попыток.
        let settings = SourcePreferences(
            yandex: .noPlus, priority: [.yandex, .soundcloud, .youtube])
        let trace = SourceTrace()
        let routes = makeRoutes(
            preferences: SourcePreferencesBox(settings), trace: trace, reply: reply)

        switch reply {
        case .noMatch:
            #expect(try await routes.resolveRoute(recommendation).provider == .youtube)
            #expect(trace.events.withLock { $0 } == ["lookup:first", "play:first"])
        case .unavailable:
            #expect(try await routes.resolveRoute(recommendation).provider == .youtube)
            #expect(
                trace.events.withLock { $0 } == ["lookup:first", "play:sc-first", "play:first"])
        case .cancelled:
            await #expect(throws: CancellationError.self) {
                try await routes.resolveRoute(recommendation)
            }
            #expect(trace.events.withLock { $0 } == ["lookup:first", "play:sc-first"])
            #expect(routes.provider(of: recommendation.id) == nil)
        case .match:
            Issue.record("This test requires an unavailable SoundCloud stream")
        }
    }

    @Test func aSavedRecommendationEntersTheQueueAsALocalTrack() async throws {
        let station = makeStation()
        let candidates = try recommendations(await station.start(Self.seed))
        let paths = temporaryPaths()
        let app = AppModel(paths: paths, store: try LibraryStore(paths: paths))
        let track = LibraryTrack(
            id: "saved", title: "first", artistName: "Radiohead", albumTitle: nil,
            durationMs: 180_000,
            gainDB: 0, createdAt: "2026-01-01", provider: .soundcloud, providerID: "sc-first",
            fileRelativePath: "Music/first.caf", codec: .opus, kbps: 96, sizeBytes: 1024,
            coverSHA256: nil, coverTintHex: nil)
        let snapshot = AppLibraryState.Snapshot([track])
        _ = app.libraryState.updateMusic(snapshot, onChange: { _ in })

        #expect(app.queueContents(for: candidates) == [.track(track)])
        #expect(app.streamCandidates.isEmpty)
    }

    private static var seed: RadioSeed { .wave(Wave(mode: .mix, seeds: [row("seed")])) }

    private static func row(_ id: String) -> Candidate {
        Candidate(
            provider: .youtube, providerID: id, title: id, artist: "Radiohead", album: nil,
            durationSeconds: 180, thumbnailURL: nil)
    }

    private func makeStation() -> RadioStation {
        RadioStation(
            source: WavePages(first: Self.row("first"), next: Self.row("next")),
            continueSimilar: { false }, batchSize: 1)
    }

    private func recommendations(_ answer: RadioAnswer) throws -> [Candidate] {
        guard case .tracks(let candidates) = answer else {
            throw TestSourceError.unexpectedRecommendation
        }
        return candidates
    }

    private func temporaryPaths() -> StoragePaths {
        StoragePaths(
            root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    }

    private func setPriority(_ order: [Provider], in app: AppModel) async throws {
        app.settings[.sourcePriorityOrder] = order.map(\.rawValue)
        let expected = SourcePreferences(priority: order).priorityOrder
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        let preferences = app.sources.preferences
        while preferences.current.priorityOrder != expected, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(10))
        }
        try #require(preferences.current.priorityOrder == expected)
    }

    private func makeRoutes(
        preferences: SourcePreferencesBox, trace: SourceTrace, reply: SoundCloudReply = .match
    ) -> StreamRoutes {
        let sources = [Provider.youtube, .soundcloud, .yandex].map {
            PlaybackSource(provider: $0, trace: trace, reply: reply)
        }
        let router = StreamRouter(sources: sources, preferences: preferences, book: OfferBook())
        return StreamRoutes(router: router, youtube: YouTubeSource())
    }
}

private struct WavePages: RadioSource {
    let first: Candidate
    let next: Candidate

    func radio(_ start: RadioStart) async throws -> RadioPage {
        guard start == .video("seed") else { throw TestSourceError.unexpectedRecommendation }
        return RadioPage(tracks: [first], continuation: "page-2")
    }

    func radioMore(_ continuation: String) async throws -> RadioPage {
        guard continuation == "page-2" else { throw TestSourceError.unexpectedRecommendation }
        return RadioPage(tracks: [next], continuation: nil)
    }

    func findTrack(like candidate: Candidate) async throws -> Candidate? {
        guard candidate.provider == .youtube, candidate.providerID == "seed" else {
            throw TestSourceError.unexpectedRecommendation
        }
        return candidate
    }
}

enum SoundCloudReply: Sendable { case match, noMatch, unavailable, cancelled }
private enum TestSourceError: Error { case unexpectedRecommendation, unexpectedRequest }

private final class SourceTrace: Sendable {
    let events = Mutex<[String]>([])
}

private struct PlaybackSource: OfferSource {
    let provider: Provider
    let trace: SourceTrace
    let reply: SoundCloudReply

    func lookup(_ candidate: Candidate) async throws -> [SourceOffer] {
        trace.events.withLock { $0.append("lookup:\(candidate.providerID)") }
        guard provider == .soundcloud else { throw TestSourceError.unexpectedRequest }
        guard reply != .noMatch else { return [] }
        let sameTrack = Candidate(
            provider: provider, providerID: "sc-\(candidate.providerID)", title: candidate.title,
            artist: candidate.artist, album: nil, durationSeconds: candidate.durationSeconds,
            thumbnailURL: nil)
        return [
            SourceOffer(
                candidate: sameTrack, saveQuality: nil, streamQuality: .soundcloudExpected,
                uploader: "Radiohead")
        ]
    }

    func playableStream(providerID: String) async throws -> PlayableStream {
        trace.events.withLock { $0.append("play:\(providerID)") }
        if provider == .soundcloud, reply == .unavailable { throw URLError(.cannotConnectToHost) }
        if provider == .soundcloud, reply == .cancelled { throw CancellationError() }
        let url = URL(filePath: "/\(providerID).aac")
        return PlayableStream(url: url, durationSeconds: 180)
    }

    func searchOffers(_ query: String) async throws -> [SourceOffer] {
        throw TestSourceError.unexpectedRequest
    }
    func resolve(providerID: String) async throws -> ResolvedStream {
        throw TestSourceError.unexpectedRequest
    }
}
