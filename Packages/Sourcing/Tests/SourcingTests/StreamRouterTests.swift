import Foundation
import Testing
import Core
@testable import Sourcing

struct StreamRouterTests {
    static let mp3 = PlayableStream(url: URL(string: "https://archive.org/download/x/11.mp3")!, durationSeconds: 286)
    static let aac = PlayableStream(url: URL(string: "https://rr1---sn-test.googlevideo.com/videoplayback?itag=140")!,
                                    durationSeconds: 285)

    func router(_ sources: [any OfferSource], book: OfferBook = OfferBook(),
                prefs: SourcePreferences = SourcePreferences()) -> StreamRouter {
        StreamRouter(sources: sources, preferences: SourcePreferencesBox(prefs), book: book)
    }

    @Test func youtubeUnlessBetterStreamIsKnown() {
        let vbr = OfferBook.with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia, streamKbps: 185)])
        #expect(router([], book: vbr).choices(for: Tracks.yt).map(\.provider) == [.youtube, .archive])
        let cbr = OfferBook.with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia, streamKbps: 320)])
        #expect(router([], book: cbr).choices(for: Tracks.yt).map(\.provider) == [.archive, .youtube])
        #expect(router([]).choices(for: Tracks.yt).map(\.provider) == [.youtube])
    }

    @Test func manualPriorityLooksUpOnlyMissingHigherSourceAndUsesNewSnapshot() async throws {
        let soundcloud = Candidate.make(.soundcloud, "s", "True Love Waits", "Radiohead", seconds: 285)
        let match = SourceOffer(candidate: soundcloud, saveQuality: .soundcloudExpected,
                                streamQuality: .soundcloudExpected, uploader: "Radiohead")
        let sc = FakeOfferSource(provider: .soundcloud, lookupOffers: [match], stream: Self.mp3)
        let yt = FakeOfferSource(provider: .youtube, stream: Self.aac)
        let archive = FakeOfferSource(provider: .archive, stream: Self.mp3)
        let settings = SourcePreferencesBox()
        let r = StreamRouter(sources: [yt, sc, archive], preferences: settings, book: .with(Tracks.yt, [.youtube(Tracks.yt)]))
        #expect(try await r.playableStream(for: Tracks.yt).provider == .youtube)
        settings.set(SourcePreferences(priority: [.soundcloud, .youtube]))
        #expect(try await r.playableStream(for: Tracks.yt).provider == .soundcloud)
        #expect(sc.lookups.all == [Tracks.yt.id])
        #expect(archive.lookups.all.isEmpty)
        settings.set(settings.current.setting(.soundcloud, enabled: false))
        #expect(try await r.playableStream(for: Tracks.yt).provider == .youtube)
        #expect(sc.lookups.all.count == 1)
    }

    @Test func failedStreamFallsToNext() async throws {
        let youtube = FakeOfferSource(provider: .youtube, streamError: URLError(.timedOut))
        let archive = FakeOfferSource(provider: .archive, stream: Self.mp3)
        let r = router([youtube, archive], book: .with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia)]))
        #expect(try await r.playableStream(for: Tracks.yt) == RoutedStream(stream: Self.mp3, candidate: Tracks.ia))
        #expect(youtube.streams.all == [Tracks.yt.providerID])
    }

    @Test func manualLookupTimeoutUsesKnownStreamAndSkipsUnavailableAccount() async throws {
        let sc = FakeOfferSource(provider: .soundcloud, delay: 5)
        let yt = FakeOfferSource(provider: .youtube, stream: Self.aac)
        let ya = FakeOfferSource(provider: .yandex)
        let settings = SourcePreferencesBox(SourcePreferences(yandex: .noPlus, priority: [.yandex, .soundcloud]))
        let r = StreamRouter(sources: [yt, sc, ya], preferences: settings, book: OfferBook(), lookupDeadline: 0.03)
        #expect(try await r.playableStream(for: Tracks.yt).provider == .youtube)
        #expect(sc.lookups.all == [Tracks.yt.id])
        #expect(ya.lookups.all.isEmpty)
    }

    @Test func manualFallbackLooksUpLowerProviderAfterOnlyKnownStreamFails() async throws {
        let yt = FakeOfferSource(provider: .youtube, streamError: URLError(.timedOut))
        let soundcloud = Candidate.make(.soundcloud, "s", "True Love Waits", "Radiohead", seconds: 285)
        let match = SourceOffer(candidate: soundcloud, saveQuality: .soundcloudExpected,
                                streamQuality: .soundcloudExpected, uploader: "Radiohead")
        let sc = FakeOfferSource(provider: .soundcloud, lookupOffers: [match], stream: Self.mp3)
        let r = router([yt, sc], prefs: SourcePreferences(priority: [.youtube, .soundcloud]))
        #expect(try await r.playableStream(for: Tracks.yt).provider == .soundcloud)
        #expect(yt.streams.all == [Tracks.yt.providerID] && sc.lookups.all == [Tracks.yt.id])
    }

    @Test func manualFallbackDiscoversMiddleSourceBeforeKnownLowerStream() async throws {
        let yt = FakeOfferSource(provider: .youtube, streamError: URLError(.timedOut))
        let ya = Candidate.make(.yandex, "y", "True Love Waits", "Radiohead", seconds: 285)
        let match = SourceOffer(candidate: ya, saveQuality: .yandexExpected, streamQuality: .yandexExpected)
        let yandex = FakeOfferSource(provider: .yandex, lookupOffers: [match], stream: Self.mp3)
        let archive = FakeOfferSource(provider: .archive, stream: Self.mp3)
        let book = OfferBook.with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia)])
        let r = router([yt, yandex, archive], book: book,
                       prefs: SourcePreferences(yandex: .ready, priority: [.youtube, .yandex, .archive]))
        #expect(try await r.playableStream(for: Tracks.yt).provider == .yandex)
        #expect(yandex.lookups.all == [Tracks.yt.id] && archive.streams.all.isEmpty)
    }

    @Test func lastFailureNamesItsSource() async {
        let archive = FakeOfferSource(provider: .archive, streamError: URLError(.cannotConnectToHost))
        let r = router([archive], book: .with(Tracks.iaLive, [.flac(Tracks.iaLive)]))
        await #expect(throws: SourceAccessError.unreachable(.archive)) { try await r.playableStream(for: Tracks.iaLive) }
    }

    @Test func cancellationIsNotFallenThrough() async {
        let youtube = FakeOfferSource(provider: .youtube, streamError: CancellationError())
        let archive = FakeOfferSource(provider: .archive, stream: Self.mp3)
        let r = router([youtube, archive], book: .with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia)]))
        await #expect(throws: CancellationError.self) { try await r.playableStream(for: Tracks.yt) }
        #expect(archive.streams.all.isEmpty)
    }

    @Test func switchedOffSourceIsSaid() async {
        let r = router([FakeOfferSource(provider: .youtube, stream: Self.aac)], prefs: SourcePreferences(disabled: [.youtube]))
        await #expect(throws: SourceAccessError.disabled(.youtube)) { try await r.playableStream(for: Tracks.yt) }
    }
}
