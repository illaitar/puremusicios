import AVFoundation
import Core
import Foundation
import Testing

@testable import Sourcing

struct ZaycevSourceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLASTINKA_ZAYCEV_LIVE"] == "1"))
    func guestCatalogAndWaveRouteProduceAFullPlayableAudioAsset() async throws {
        let source = ZaycevSource()
        let preferences = SourcePreferencesBox(SourcePreferences(priority: [.zaycev, .youtube]))
        let book = OfferBook()
        let search = MultiSourceSearch(
            sources: [source], preferences: preferences, book: book, status: SourceStatusBoard())
        let rows = try await search.search("Баста Моя игра")
        #expect(rows.contains { $0.id == "zaycev:6717082" })

        let recommendation = Candidate.make(
            .youtube, "wave-result", "Моя игра", "Баста", seconds: 270)
        let router = StreamRouter(sources: [source], preferences: preferences, book: book)
        let route = try await router.playableStream(for: recommendation)
        #expect(route.provider == .zaycev)
        let asset = AVURLAsset(url: route.stream.url)
        #expect(try await asset.load(.isPlayable))
        let seconds = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(abs(seconds - 270) <= 4)
        #expect(!tracks.isEmpty)
    }

    @Test func guestSearchUsesCatalogOrderAndOnlyOffersPlayableTracks() async throws {
        let source = makeSource()
        let offers = try await source.searchOffers("Баста Моя игра")
        #expect(offers.map(\.candidate.providerID) == ["6717082"])
        let offer = try #require(offers.first)
        #expect(offer.provider == .zaycev)
        #expect(offer.candidate.durationSeconds == 270)
        #expect(offer.streamQuality?.kbps == 320)
        #expect(offer.saveQuality == nil)
        #expect(SourcePicker.assumed(offer.candidate).saveQuality == nil)
    }

    @Test(arguments: [true, false])
    func youtubeRecommendationTriesZaycevFirstAndFallsBackWhenUnavailable(available: Bool)
        async throws
    {
        let title = "Моя игра"
        let youtube = FakeOfferSource(provider: .youtube, stream: StreamRouterTests.aac)
        let router = StreamRouter(
            sources: [youtube, makeSource(available: available)],
            preferences: SourcePreferencesBox(SourcePreferences(priority: [.zaycev, .youtube])),
            book: OfferBook())
        let recommendation = Candidate.make(
            .youtube, "wave-seed-result", title, "Баста", seconds: 270)

        let route = try await router.playableStream(for: recommendation)
        #expect(route.provider == (available ? .zaycev : .youtube))
        #expect(route.candidate.title == title)
        #expect(youtube.streams.all == (available ? [] : [recommendation.providerID]))
        if available { #expect(route.stream.url.host == "dl.zaycev.net") }
    }

    @Test func rejectsAudioURLsOutsideTheSource() async {
        let source = makeSource(mediaHost: "zaycev.net.invalid")
        await #expect(throws: SourceAccessError.notStreamable(.zaycev)) {
            try await source.playableStream(providerID: "6717082")
        }
    }

    private func makeSource(available: Bool = true, mediaHost: String = "dl.zaycev.net")
        -> ZaycevSource
    {
        ZaycevSource { request in
            let url = try #require(request.url)
            #expect(!request.httpShouldHandleCookies)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body: String
            switch url.path {
            case "/api/external/pages/search/tracks":
                #expect(
                    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?
                        .value == "Баста Моя игра")
                body = """
                    {"trackIds":[6717082,2],"tracksInfo":{
                      "2":{"track":"Locked","playbackEnabled":false,"duration":"01:30"},
                      "6717082":{"track":"Моя игра","artistName":"Баста","duration":"04:30",
                                 "playbackEnabled":true,"bitrate":320}}}
                    """
            case "/api/external/track/filezmeta":
                #expect(request.httpMethod == "POST")
                let requestBody = try #require(request.httpBody)
                let json = try #require(
                    JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
                #expect(json["trackIds"] as? [Int] == [6_717_082])
                #expect(json["subscription"] as? Bool == false)
                body =
                    available
                    ? #"{"tracks":[{"id":6717082,"streaming":"guest-locator"}]}"#
                    : #"{"tracks":[{"id":6717082,"streaming":null}]}"#
            case "/api/external/track/play/guest-locator":
                body = #"{"url":"https://\#(mediaHost)/music/example"}"#
            default:
                Issue.record("Unexpected request to \(url.path)")
                throw URLError(.unsupportedURL)
            }
            return (
                Data(body.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
    }
}
