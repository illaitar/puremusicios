import Foundation
import Testing
import Core
@testable import Sourcing

extension OfferBook {
    /// Книга с одной строкой поиска.
    static func with(_ display: Candidate, _ offers: [SourceOffer]) -> OfferBook {
        let book = OfferBook()
        book.record([MergedTrack(display: display, offers: offers)])
        return book
    }
}

struct SourcePickerTests {
    @Test(arguments: [false, true])
    func anExactZaycevIDCanBeRetriedAfterRestart(manual: Bool) async throws {
        let row = Candidate.make(.zaycev, "42", "True Love Waits", "Radiohead", seconds: 285)
        let prefs = SourcePreferences(priority: manual ? [.zaycev] : [])
        let source = FakeOfferSource(provider: .zaycev)
        let empty = picker([source], prefs: prefs)
        #expect(empty.knownBest(for: row) == nil)
        #expect(try await empty.attempts(for: row).map(\.candidate.id) == [row.id])
        #expect(source.lookups.all.isEmpty)

        let locked = picker([source], book: .with(row, [.streamOnly(row)]), prefs: prefs)
        await #expect(throws: SourceAccessError.downloadNotAllowed(.zaycev)) {
            try await locked.attempts(for: row)
        }
    }

    @Test func manualPriorityChecksMissingHigherProviderEvenWithKnownLossless() async throws {
        let soundcloud = Candidate.make(.soundcloud, "s", "True Love Waits", "Radiohead", seconds: 285)
        let match = SourceOffer(candidate: soundcloud, saveQuality: .soundcloudExpected,
                                streamQuality: .soundcloudExpected, uploader: "Radiohead")
        let source = FakeOfferSource(provider: .soundcloud, lookupOffers: [match])
        let known = OfferBook.with(Tracks.yt, [.youtube(Tracks.yt), .flac(Tracks.ia)])
        let p = picker([source], book: known, prefs: SourcePreferences(priority: [.soundcloud, .archive]))
        #expect(try await p.attempts(for: Tracks.yt).map(\.provider) == [.soundcloud, .archive, .youtube])
        #expect(source.lookups.all == [Tracks.yt.id])
    }

    func picker(_ sources: [any OfferSource], book: OfferBook = OfferBook(),
                prefs: SourcePreferences = SourcePreferences(jamendoClientID: "k"), deadline: Double = 1) -> SourcePicker {
        SourcePicker(sources: sources, preferences: SourcePreferencesBox(prefs), book: book, lookupDeadline: deadline)
    }

    @Test func searchRowUsesBookWithoutLookup() async throws {
        let archive = FakeOfferSource(provider: .archive, offers: [.flac(Tracks.ia)])
        let p = picker([FakeOfferSource(provider: .youtube), archive],
                       book: .with(Tracks.yt, [.flac(Tracks.ia), .youtube(Tracks.yt)]))
        let attempts = try await p.attempts(for: Tracks.yt)
        #expect(attempts.map(\.provider) == [.archive, .youtube])
        #expect(attempts[0].candidate.providerID == Tracks.ia.providerID)
        // Название, альбом и обложка — как в строке, которую видел пользователь.
        #expect(attempts[0].candidate.thumbnailURL == Tracks.yt.thumbnailURL)
        #expect(attempts[0].candidate.durationSeconds == 286)
        #expect(archive.lookups.all.isEmpty)
    }

    @Test func rowNotFromSearchLooksUpConfirmedTwin() async throws {
        let archive = FakeOfferSource(provider: .archive, lookupOffers: [.flac(Tracks.iaLive), .flac(Tracks.ia)])
        let attempts = try await picker([FakeOfferSource(provider: .youtube), archive]).attempts(for: Tracks.yt)
        #expect(attempts.map(\.candidate.providerID) == [Tracks.ia.providerID, Tracks.yt.providerID])
        #expect(archive.lookups.all == [Tracks.yt.id])
    }

    @Test func rowWithoutDurationOrAlbumDoesNotTrustLookup() async throws {
        // Подсказка: длительности нет — концертная запись с тем же названием сохранилась бы вместо студийной.
        let suggestion = Candidate.make(.youtube, "s1", "True Love Waits", "Radiohead")
        let archive = FakeOfferSource(provider: .archive, lookupOffers: [.flac(Tracks.iaLive)])
        #expect(try await picker([archive]).attempts(for: suggestion).map(\.provider) == [.youtube])
    }

    @Test func slowLookupIsCut() async throws {
        let archive = FakeOfferSource(provider: .archive, offers: [.flac(Tracks.ia)], delay: 5)
        let started = ContinuousClock.now
        #expect(try await picker([archive], deadline: 0.2).attempts(for: Tracks.yt).map(\.provider) == [.youtube])
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func disabledSourcesAreSkipped() async throws {
        let p = picker([], book: .with(Tracks.yt, [.flac(Tracks.ia), .youtube(Tracks.yt)]),
                       prefs: SourcePreferences(disabled: [.archive]))
        #expect(try await p.attempts(for: Tracks.yt).map(\.provider) == [.youtube])
    }

    @Test func streamOnlyRowSaysDownloadNotAllowed() async {
        let p = picker([], book: .with(Tracks.jam, [.streamOnly(Tracks.jam)]))
        await #expect(throws: SourceAccessError.downloadNotAllowed(.jamendo)) { try await p.attempts(for: Tracks.jam) }
    }

    @Test func streamOnlyRowFallsBackToConfirmedTwin() async throws {
        let youtube = FakeOfferSource(provider: .youtube, offers: [.youtube(Tracks.yt)])
        let attempts = try await picker([youtube], book: .with(Tracks.jam, [.streamOnly(Tracks.jam)])).attempts(for: Tracks.jam)
        #expect(attempts.map(\.provider) == [.youtube])
        #expect(attempts[0].candidate.title == Tracks.jam.title)
    }

    @Test func reasonsWhenNothingToSave() async {
        let allOff = SourcePreferences(disabled: Set(Provider.allCases))
        await #expect(throws: SourceAccessError.allDisabled) { try await picker([], prefs: allOff).attempts(for: Tracks.yt) }
        await #expect(throws: SourceAccessError.disabled(.youtube)) {
            try await picker([FakeOfferSource(provider: .archive)], prefs: SourcePreferences(disabled: [.youtube]))
                .attempts(for: Tracks.yt)
        }
        await #expect(throws: SourceAccessError.notConfigured(.jamendo)) {
            try await picker([], book: .with(Tracks.jam, [.flac(Tracks.jam)]), prefs: SourcePreferences())
                .attempts(for: Tracks.jam)
        }
    }

    @Test func knownBestNeedsNoNetwork() {
        let p = picker([], book: .with(Tracks.yt, [.flac(Tracks.ia), .youtube(Tracks.yt)]))
        #expect(p.knownBest(for: Tracks.yt)?.provider == .archive)
        let suggestion = Candidate.make(.youtube, "s", "X", "Y")
        #expect(p.knownBest(for: suggestion) == .youtube(suggestion))
    }
}
