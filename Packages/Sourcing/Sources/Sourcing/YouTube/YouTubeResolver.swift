import Foundation
import YouTubeKit

/// Прямые ссылки на потоки YouTube. Порядок (§3.2 спеки):
/// 1. быстрый путь — InnerTube `player` клиентом VISIONOS (`InnerTubePlayer`): ~0.2–0.8 с, ссылки без n и подписи;
///    выбранная ссылка проверяется запросом хвоста файла (ловит «первый кусок 206, дальше 403»);
/// 2. фолбэк — YouTubeKit, только локальное извлечение (`.local`): 6–7 с. Им же — при любом сбое быстрого пути,
///    кроме отмены, «нет сети» и стены сети (бот-проверка, 429: `SourceError.youtubeBlocked` — YouTubeKit упал бы
///    так же, только медленнее и с лишними запросами с уже подозрительного адреса).
public struct YouTubeResolver: Sendable {
    /// Ссылки на все потоки видео.
    typealias StreamURLs = @Sendable (_ videoID: String) async throws -> [URL]
    /// Проверка конца файла: HTTP-статус ответа на запрос хвоста.
    typealias Probe = @Sendable (_ url: URL) async throws -> Int

    /// Потолок на поиск потока для прослушки: YouTubeKit на устройстве бывал молча зависшим.
    public static let playableTimeoutSeconds: Double = 30

    let fast: StreamURLs?
    let streamURLs: StreamURLs
    let probe: Probe?
    let playableTimeout: Double
    /// «YouTube не пускает сеть до T»: ставится отказом, снимается удачным resolve (см. `YouTubeBlock`).
    let block: YouTubeBlock

    /// Быстрый путь со своим visitorData (первый запрос получит его из ответа на проверку бота) и фолбэк YouTubeKit.
    public init() {
        self.init(player: InnerTubePlayer())
    }

    /// Быстрый путь через `player` (у YouTubeSource — с visitorData поиска) и фолбэк YouTubeKit.
    public init(player: InnerTubePlayer, block: YouTubeBlock = YouTubeBlock()) {
        self.init(fast: { try await player.streamURLs(videoID: $0) }, streamURLs: Self.youTubeKitStreamURLs,
                  probe: { try await player.probeTail($0) }, block: block)
    }

    init(fast: StreamURLs? = nil, streamURLs: @escaping StreamURLs, probe: Probe? = nil,
         playableTimeout: Double = YouTubeResolver.playableTimeoutSeconds, block: YouTubeBlock = YouTubeBlock()) {
        self.block = block
        self.fast = fast
        self.streamURLs = streamURLs
        self.probe = probe
        self.playableTimeout = playableTimeout
    }

    /// Только .local: удалённый способ отправил бы id видео на чужой сервер (§8 спеки). Ссылки TVHTML5 до своего
    /// availableAt отвечают 403 (рекламная задержка ~6 с) — ждём её, прежде чем отдать.
    static let youTubeKitStreamURLs: StreamURLs = { videoID in
        let streams = try await YouTube(videoID: videoID, methods: [.local]).streams
        let wait = availabilityWait(streams.map { ($0.url, $0.availableAt) }, now: Date())
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        return streams.map(\.url)
    }

    /// Сколько ждать до доступности звуковых ссылок 140/251 (самой поздней), не больше 10 с.
    static func availabilityWait(_ streams: [(url: URL, availableAt: Date)], now: Date) -> TimeInterval {
        let audio = streams.filter { YouTubeStreamPicker.preferredItags.contains(YouTubeStreamPicker.query($0.url)["itag"] ?? "") }
        let latest = audio.map { $0.availableAt.timeIntervalSince(now) }.max() ?? 0
        return min(10, max(0, latest))
    }

    /// Чем добыт поток: путь, ссылки (для кэша) и почему не сработал быстрый путь.
    struct Resolution<Value: Sendable>: Sendable {
        var value: Value
        var urls: [URL]
        var path: ResolveLog.Path
        /// Причина фолбэка («status-LOGIN_REQUIRED», «probe-403»…); nil — быстрый путь сработал или его нет.
        var fallback: String?
    }

    public func resolve(videoID: String) async throws -> ResolvedStream {
        try await saveStream(videoID: videoID).value
    }

    /// Поток для прослушки (itag 140) под жёстким сроком: по сроку — URLError.timedOut, отмена вызывающего — сразу.
    public func playableStream(videoID: String) async throws -> PlayableStream {
        try await playable(videoID: videoID).value
    }

    /// Для сохранения: 251 → 250 (Opus) → 140 (AAC), как `YouTubeStreamPicker.pick`.
    func saveStream(videoID: String, trace: FallbackTrace? = nil,
                    allowYouTubeKit: Bool = true) async throws -> Resolution<ResolvedStream> {
        try await run(videoID, trace: trace, allowYouTubeKit: allowYouTubeKit) { urls in
            guard let stream = YouTubeStreamPicker.pick(from: urls, videoID: videoID) else { throw SourceError.youtubeNoAudioStream }
            return (stream, stream.url)
        }
    }

    func playable(videoID: String, trace: FallbackTrace? = nil) async throws -> Resolution<PlayableStream> {
        do {
            return try await Deadline.run(seconds: playableTimeout) { [self] in
                try await run(videoID, trace: trace) { urls in
                    let stream = try YouTubeStreamPicker.playable(from: urls, videoID: videoID)
                    return (stream, stream.url)
                }
            }
        } catch {
            throw Self.classify(error)
        }
    }

    /// Пре-резолв: только быстрый путь, без проверки хвоста (никаких медиа) и без YouTubeKit. Ссылки годятся для
    /// прослушки (есть 140) — иначе ошибка. Быстрого пути нет → FastPathError.status("нет быстрого пути").
    /// Стена сети здесь тоже ставит паузу (`block`), удача — снимает; саму паузу проверяет вызывающий.
    func prefetch(videoID: String) async throws -> [URL] {
        guard let fast else { throw FastPathError.status("нет быстрого пути") }
        do {
            let urls = try await fast(videoID)
            _ = try YouTubeStreamPicker.playable(from: urls)
            block.clear()
            return urls
        } catch let error as FastPathError where error.isBlock {
            block.markBlocked()
            throw error
        }
    }

    private func run<Value: Sendable>(_ videoID: String, trace: FallbackTrace?, allowYouTubeKit: Bool = true,
                                      select: @Sendable ([URL]) throws -> (Value, URL)) async throws -> Resolution<Value> {
        var reason: String?
        if let fast {
            do {
                let urls = try await fast(videoID)
                let (value, chosen) = try select(urls)
                if let probe {
                    let status = try await probe(chosen)
                    guard status == 206 || status == 200 else { throw FastPathError.probe(status) }
                }
                block.clear()
                return Resolution(value: value, urls: urls, path: .visionos)
            } catch {
                if Self.endsTheResolve(error) { throw Self.classify(error) }
                reason = Self.fallbackReason(error)
                trace?.set(reason)
                if let fast = error as? FastPathError, fast.isBlock {
                    // Стена сети: YouTubeKit упрётся в неё же. Пауза фоновой сети, честная ошибка, без фолбэка.
                    block.markBlocked()
                    throw SourceError.youtubeBlocked
                }
                if !allowYouTubeKit { throw error }
            }
        }
        guard allowYouTubeKit else { throw SourceError.youtubeNoAudioStream }
        let urls: [URL]
        do {
            urls = try await streamURLs(videoID)
        } catch {
            throw Self.classify(error)
        }
        let stream = try select(urls).0
        block.clear()
        return Resolution(value: stream, urls: urls, path: .youtubekit, fallback: reason)
    }

    /// Отмена и «нет сети» — сразу ошибка, без фолбэка.
    static func endsTheResolve(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return code == .cancelled || code == .notConnectedToInternet || code == .dataNotAllowed
    }

    static func fallbackReason(_ error: Error) -> String {
        if let fast = error as? FastPathError { return fast.reason }
        if let url = error as? URLError { return "urlerror-\(url.code.rawValue)" }
        if case SourceError.youtubeNoAudioStream = error { return "no-itag" }
        return "error"
    }

    /// Сетевой сбой остаётся URLError (дальше он станет «проверь сеть или VPN»), отмена остаётся отменой,
    /// и только настоящая неудача извлечения становится SourceError.youtubeExtraction.
    /// YouTubeKit 0.4.11 URLError не заворачивает: Task.retry (Extensions/Retry.swift:20-33) бросает последнюю
    /// ошибку как есть. Размотка NSUnderlyingError — страховка на будущие версии.
    static func classify(_ error: Error) -> Error {
        if error is CancellationError || error is SourceError { return error }
        var current: Error? = error
        var depth = 0
        while let e = current, depth < 8 {
            if let urlError = e as? URLError { return urlError }
            current = (e as NSError).userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        return SourceError.youtubeExtraction(String(reflecting: error))
    }
}
