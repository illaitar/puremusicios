import Foundation
import Synchronization
import Testing
@testable import Sourcing

/// Быстрый поток: InnerTube `player` клиентом VISIONOS 1.02 на music.youtube.com. Фикстуры — живые ответы 2026-12-06
/// (урезаны до 4 форматов; ip, sig, узлы и id сессии заменены):
/// - player-visionos-airbag: {videoId:"jNY_wLukVW0"} с X-Goog-Visitor-Id из поиска — OK, прямые ссылки без n;
/// - player-visionos-login-required: то же без visitorData — «подтвердите, что вы не бот» и свежий visitorData.
struct InnerTubePlayerTests {
    static let airbag = "jNY_wLukVW0"

    /// Ответ player с подменой форматов (для синтетических случаев).
    static func editedPlayer(_ edit: (inout [[String: Any]]) throws -> Void) throws -> Data {
        var root = try Fixture.json("player-visionos-airbag")
        var streaming = try #require(root["streamingData"] as? [String: Any])
        var formats = try #require(streaming["adaptiveFormats"] as? [[String: Any]])
        try edit(&formats)
        streaming["adaptiveFormats"] = formats
        root["streamingData"] = streaming
        return try JSONSerialization.data(withJSONObject: root)
    }

    static func index(_ formats: [[String: Any]], itag: Int) throws -> Int {
        try #require(formats.firstIndex { $0["itag"] as? Int == itag })
    }

    @Test func requestIsVisionOSOnMusicYouTube() throws {
        let r = InnerTubePlayer.request(videoID: Self.airbag, visitorData: "CgtWSVNJVE9S")
        #expect(r.url?.absoluteString == "https://music.youtube.com/youtubei/v1/player?prettyPrint=false")
        #expect(r.httpMethod == "POST")
        #expect(r.httpShouldHandleCookies == false)
        #expect(r.value(forHTTPHeaderField: "X-Youtube-Client-Name") == "101")
        #expect(r.value(forHTTPHeaderField: "X-Youtube-Client-Version") == "1.02")
        #expect(r.value(forHTTPHeaderField: "X-Goog-Visitor-Id") == "CgtWSVNJVE9S")
        #expect(r.value(forHTTPHeaderField: "User-Agent")?.contains("Version/26.0 Safari") == true)
        let body = Fixture.body(r)
        #expect(body["videoId"] as? String == Self.airbag)
        #expect(body["contentCheckOk"] as? Bool == true && body["racyCheckOk"] as? Bool == true)
        let client = try #require((body["context"] as? [String: Any])?["client"] as? [String: Any])
        #expect(client["clientName"] as? String == "VISIONOS")
        #expect(client["clientVersion"] as? String == "1.02")
        #expect(client["deviceMake"] as? String == "Apple")
        #expect(client["deviceModel"] as? String == "RealityDevice17,1")
        #expect(client["osName"] as? String == "visionOS")
        #expect(client["osVersion"] as? String == "26.5.23O471")
        // Без visitorData заголовка нет вовсе.
        #expect(InnerTubePlayer.request(videoID: Self.airbag, visitorData: nil)
            .value(forHTTPHeaderField: "X-Goog-Visitor-Id") == nil)
    }

    /// OK: прямые ссылки; для прослушки — 140 с длительностью из dur, для сохранения — 251.
    @Test func okAnswerGivesDirectLinks() throws {
        guard case .links(let urls) = try InnerTubePlayer.parse(try Fixture.data("player-visionos-airbag")) else {
            Issue.record("ждали ссылки")
            return
        }
        #expect(urls.count == 4)
        #expect(urls.allSatisfy { $0.host() == "rr3---sn-fixture.googlevideo.com" })
        let playable = try YouTubeStreamPicker.playable(from: urls)
        #expect(YouTubeStreamPicker.query(playable.url)["itag"] == "140")
        #expect(playable.durationSeconds == 287.879)
        #expect(YouTubeStreamPicker.pick(from: urls)?.formatID == "251")
    }

    @Test func botCheckCarriesFreshVisitorData() throws {
        let answer = try InnerTubePlayer.parse(try Fixture.data("player-visionos-login-required"))
        #expect(answer == .loginRequired(visitorData: "CgtMT0dJTlJFUVVJUkVEKOLA0tgG"))
    }

    @Test func otherStatusesAndJunkAreFastPathErrors() throws {
        let unplayable = Data(#"{"playabilityStatus":{"status":"UNPLAYABLE","reason":"x"}}"#.utf8)
        #expect(throws: FastPathError.status("UNPLAYABLE")) { try InnerTubePlayer.parse(unplayable) }
        #expect(throws: FastPathError.notJSON) { try InnerTubePlayer.parse(Data("<html>".utf8)) }
    }

    /// Ссылка с n= или только signatureCipher — нужен JS плеера: ответ непригоден целиком.
    @Test func cipheredAudioMakesTheAnswerUnusable() throws {
        let withN = try Self.editedPlayer { formats in
            let i = try Self.index(formats, itag: 140)
            formats[i]["url"] = (formats[i]["url"] as? String ?? "") + "&n=abcDEF"
        }
        #expect(throws: FastPathError.ciphered) { try InnerTubePlayer.parse(withN) }
        let cipherOnly = try Self.editedPlayer { formats in
            let i = try Self.index(formats, itag: 251)
            formats[i]["url"] = nil
            formats[i]["signatureCipher"] = "s=xx&sp=sig&url=https%3A%2F%2Frr3"
        }
        #expect(throws: FastPathError.ciphered) { try InnerTubePlayer.parse(cipherOnly) }
    }

    /// DRM и дублированная (не исходная) звуковая дорожка не берутся.
    @Test func drmAndDubbedFormatsAreDropped() throws {
        let data = try Self.editedPlayer { formats in
            var drm = formats[try Self.index(formats, itag: 140)]
            drm["drmFamilies"] = ["WIDEVINE"]
            drm["url"] = "https://rr3---sn-fixture.googlevideo.com/videoplayback?itag=140&drm=1"
            var dubbed = formats[try Self.index(formats, itag: 251)]
            dubbed["audioTrack"] = ["displayName": "English (dubbed)", "audioIsDefault": false]
            dubbed["url"] = "https://rr3---sn-fixture.googlevideo.com/videoplayback?itag=251&dub=1"
            formats.insert(contentsOf: [drm, dubbed], at: 0)
        }
        guard case .links(let urls) = try InnerTubePlayer.parse(data) else {
            Issue.record("ждали ссылки")
            return
        }
        #expect(urls.count == 4)
        #expect(!urls.contains { $0.query()?.contains("drm=1") == true || $0.query()?.contains("dub=1") == true })
    }

    /// Транспорт player: отвечает по очереди; пишет заголовок X-Goog-Visitor-Id каждого запроса.
    final class PlayerServer: Sendable {
        let answers: Mutex<[(Data, Int)]>
        let visitors = Mutex<[String?]>([])
        init(_ answers: [(Data, Int)]) { self.answers = Mutex(answers) }
        var transport: InnerTubeSearch.Transport {
            { request in
                self.visitors.withLock { $0.append(request.value(forHTTPHeaderField: "X-Goog-Visitor-Id")) }
                let (data, status) = self.answers.withLock { $0.isEmpty ? (Data(), 500) : $0.removeFirst() }
                return (data, Fixture.response(request, status))
            }
        }
    }

    /// Проверка на бота: один повтор со свежим visitorData из того же ответа; он же остаётся для следующих.
    @Test func botCheckIsRetriedOnceWithFreshVisitorData() async throws {
        let server = PlayerServer([(try Fixture.data("player-visionos-login-required"), 200),
                                   (try Fixture.data("player-visionos-airbag"), 200)])
        let visitor = VisitorData()
        let player = InnerTubePlayer(transport: server.transport, visitor: visitor)
        let urls = try await player.streamURLs(videoID: Self.airbag)
        #expect(urls.count == 4)
        #expect(server.visitors.withLock { $0 } == [nil, "CgtMT0dJTlJFUVVJUkVEKOLA0tgG"])
        #expect(visitor.current == "CgtMT0dJTlJFUVVJUkVEKOLA0tgG")
    }

    @Test func secondBotCheckGivesUp() async throws {
        let login = try Fixture.data("player-visionos-login-required")
        let server = PlayerServer([(login, 200), (login, 200), (login, 200)])
        let player = InnerTubePlayer(transport: server.transport, visitor: VisitorData())
        await #expect(throws: FastPathError.botCheck) {
            try await player.streamURLs(videoID: Self.airbag)
        }
        #expect(server.visitors.withLock { $0.count } == 2)
    }

    @Test func httpErrorIsAFastPathError() async throws {
        let player = InnerTubePlayer(transport: PlayerServer([(Data(), 403)]).transport, visitor: VisitorData())
        await #expect(throws: FastPathError.http(403)) { try await player.streamURLs(videoID: Self.airbag) }
    }

    /// visitorData ловится в общем `send` поиска (и подсказок, и альбомов) и уходит в player того же источника.
    @Test func searchResponsesFeedTheVisitorData() async throws {
        let search = Data(#"{"responseContext":{"visitorData":"CgtTRUFSQ0hFRA%3D%3D","maxAgeSeconds":0},"contents":{}}"#.utf8)
        let routes = RoutingTransport { path, _ in path == "/youtubei/v1/search" ? search : nil }
        let visitor = VisitorData()
        let searcher = InnerTubeSearch(transport: routes.transport, visitor: visitor)
        _ = try await searcher.songs("radiohead")
        #expect(visitor.current == "CgtTRUFSQ0hFRA%3D%3D")
        // Ответ без visitorData прежний не стирает.
        let bare = InnerTubeSearch(transport: Fixture.ok(try Fixture.data("songs-radiohe")), visitor: visitor)
        _ = try await bare.songs("radiohe")
        #expect(visitor.current == "CgtTRUFSQ0hFRA%3D%3D")
    }

    /// Проверка конца файла: GET последних 1024 байт по clen, без cookie.
    @Test func tailProbeAsksForTheLastKilobyte() async throws {
        let seen = Mutex<[URLRequest]>([])
        let player = InnerTubePlayer(transport: { request in
            seen.withLock { $0.append(request) }
            return (Data(count: 1024), Fixture.response(request, 206))
        }, visitor: VisitorData())
        let url = YouTubeStreamPickerTests.aac   // clen=3640000
        #expect(try await player.probeTail(url) == 206)
        let request = try #require(seen.withLock { $0.first })
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=3638976-3639999")
        #expect(request.httpShouldHandleCookies == false)
        // Без clen проверять нечем — непригодно.
        await #expect(throws: FastPathError.probe(0)) {
            try await player.probeTail(YouTubeStreamPickerTests.url("itag=140&dur=1"))
        }
    }
}

/// Порядок resolve: быстрый путь VISIONOS → проверка конца файла → иначе YouTubeKit.
struct FastPathResolverTests {
    typealias U = YouTubeStreamPickerTests
    static let fastAAC = U.url("itag=140&mime=audio%2Fmp4&clen=4662030&dur=287.879&c=VISIONOS")
    static let fastOpus = U.url("itag=251&mime=audio%2Fwebm&clen=4882214&dur=287.901&c=VISIONOS")

    final class Calls: Sendable {
        let fast = Mutex(0), slow = Mutex(0)
        let probed = Mutex<[URL]>([])
        var fastCount: Int { fast.withLock { $0 } }
        var slowCount: Int { slow.withLock { $0 } }
    }

    static func resolver(_ calls: Calls, fast: @escaping @Sendable () throws -> [URL] = { [fastAAC, fastOpus] },
                         probeStatus: Int = 206) -> YouTubeResolver {
        YouTubeResolver(fast: { _ in
            calls.fast.withLock { $0 += 1 }
            return try fast()
        }, streamURLs: { _ in
            calls.slow.withLock { $0 += 1 }
            return [U.opus, U.aac]
        }, probe: { url in
            calls.probed.withLock { $0.append(url) }
            return probeStatus
        })
    }

    @Test func fastPathWinsWithoutYouTubeKit() async throws {
        let calls = Calls()
        let resolved = try await Self.resolver(calls).playable(videoID: "jNY_wLukVW0")
        #expect(resolved.value.url == Self.fastAAC)
        #expect(resolved.value.durationSeconds == 287.879)
        #expect(resolved.path == .visionos && resolved.fallback == nil)
        #expect(resolved.urls == [Self.fastAAC, Self.fastOpus])
        #expect(calls.slowCount == 0)
        #expect(calls.probed.withLock { $0 } == [Self.fastAAC])
    }

    /// Сохранение: 251 из быстрого пути, проверяется именно он.
    @Test func savePathTakesOpusFromTheFastPath() async throws {
        let calls = Calls()
        let resolved = try await Self.resolver(calls).saveStream(videoID: "jNY_wLukVW0")
        #expect(resolved.value.formatID == "251" && resolved.value.url == Self.fastOpus)
        #expect(resolved.path == .visionos)
        #expect(calls.probed.withLock { $0 } == [Self.fastOpus])
        #expect(calls.slowCount == 0)
    }

    @Test func backgroundHandoffDoesNotRunYouTubeKitAfterFailedProbe() async throws {
        let calls = Calls()
        let source = YouTubeSource(resolver: Self.resolver(calls, probeStatus: 403))

        await #expect(throws: FastPathError.probe(403)) {
            try await source.backgroundBytes(providerID: "x")
        }
        #expect(calls.slowCount == 0)

        let saved = try await source.resolve(providerID: "x")
        #expect(saved.url == U.opus)
        #expect(calls.slowCount == 1)
    }

    @Test func backgroundHandoffStillReturnsAValidatedOpusLink() async throws {
        let calls = Calls()
        let source = YouTubeSource(resolver: Self.resolver(calls))

        let bytes = try await source.backgroundBytes(providerID: "x")
        #expect(bytes?.link.url == Self.fastOpus)
        #expect(calls.probed.withLock { $0 } == [Self.fastOpus])
        #expect(calls.slowCount == 0)
    }

    @Test(arguments: [
        (FastPathError.status("LOGIN_REQUIRED") as any Error, "status-LOGIN_REQUIRED"),
        (FastPathError.http(500), "http-500"),
        (FastPathError.ciphered, "cipher"),
        (FastPathError.notJSON, "not-json"),
        (URLError(.timedOut), "urlerror--1001"),
    ])
    func fastPathFailureFallsBackOnce(_ failure: any Error, _ reason: String) async throws {
        let calls = Calls()
        let resolved = try await Self.resolver(calls, fast: { throw failure }).playable(videoID: "jNY_wLukVW0")
        #expect(resolved.value.url == U.aac)
        #expect(resolved.path == .youtubekit && resolved.fallback == reason)
        #expect(calls.fastCount == 1 && calls.slowCount == 1)
    }

    @Test func missing140FallsBack() async throws {
        let calls = Calls()
        let resolved = try await Self.resolver(calls, fast: { [Self.fastOpus] }).playable(videoID: "x")
        #expect(resolved.path == .youtubekit && resolved.fallback == "no-itag")
        #expect(calls.probed.withLock { $0 }.isEmpty)
    }

    /// Первый кусок отдаётся, хвост — 403 (как у IOS и ANDROID_VR с PoToken): к YouTubeKit.
    @Test func failedTailProbeFallsBack() async throws {
        let calls = Calls()
        let resolved = try await Self.resolver(calls, probeStatus: 403).playable(videoID: "x")
        #expect(resolved.value.url == U.aac)
        #expect(resolved.path == .youtubekit && resolved.fallback == "probe-403")
    }

    /// Нет сети и отмена — сразу ошибка: YouTubeKit упал бы так же, только медленнее.
    @Test(arguments: [URLError.Code.notConnectedToInternet, .dataNotAllowed])
    func offlineDoesNotFallBack(_ code: URLError.Code) async throws {
        let calls = Calls()
        await #expect(throws: URLError(code)) {
            try await Self.resolver(calls, fast: { throw URLError(code) }).playableStream(videoID: "x")
        }
        #expect(calls.slowCount == 0)
    }

    @Test func cancellationDoesNotFallBack() async throws {
        let calls = Calls()
        await #expect(throws: CancellationError.self) {
            try await Self.resolver(calls, fast: { throw CancellationError() }).playableStream(videoID: "x")
        }
        #expect(calls.slowCount == 0)
    }

    /// Пре-резолв: только быстрый путь, без проверки конца файла (никаких медиа), без YouTubeKit.
    @Test func prefetchIsFastPathOnly() async throws {
        let calls = Calls()
        #expect(try await Self.resolver(calls).prefetch(videoID: "x") == [Self.fastAAC, Self.fastOpus])
        #expect(calls.probed.withLock { $0 }.isEmpty)
        await #expect(throws: FastPathError.http(500)) {
            try await Self.resolver(calls, fast: { throw FastPathError.http(500) }).prefetch(videoID: "x")
        }
        #expect(calls.slowCount == 0)
    }

    /// TVHTML5-ссылки YouTubeKit до availableAt отвечают 403: ждём самую позднюю из звуковых 140/251.
    @Test func youTubeKitLinksWaitForTheirAvailability() {
        let now = Date(timeIntervalSince1970: 1_000)
        let wait = YouTubeResolver.availabilityWait([
            (U.aac, now.addingTimeInterval(0.6)),
            (U.opus, now.addingTimeInterval(-1)),
            (U.video, now.addingTimeInterval(9)),   // видео нам не нужно
        ], now: now)
        #expect(abs(wait - 0.6) < 0.001)
        #expect(YouTubeResolver.availabilityWait([(U.aac, now.addingTimeInterval(-3))], now: now) == 0)
        #expect(YouTubeResolver.availabilityWait([(U.aac, now.addingTimeInterval(60))], now: now) == 10)
    }
}
