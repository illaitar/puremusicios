import Core
import Foundation
import Library

/// Поток в очереди плеера: что показать, пока ссылки нет. Ссылку добывает `StreamLinks`, когда он стал следующим.
/// Codable — для файла сессии (`PlayerSession`): ссылки в нём нет, она добывается заново при игре.
public struct StreamRequest: Sendable, Equatable, Codable {
    public let id: String            // Candidate.id, "youtube:<videoId>"
    public let title: String
    public let artist: String?
    public let album: String?
    public let durationSeconds: Double?
    public let artworkURL: URL?

    public init(id: String, title: String, artist: String?, album: String? = nil, durationSeconds: Double?,
                artworkURL: URL?) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSeconds = durationSeconds
        self.artworkURL = artworkURL
    }

    /// Поток прослушки, ставший первым элементом очереди.
    init(_ item: StreamItem) {
        self.init(id: item.id, title: item.title, artist: item.artist, album: item.album,
                  durationSeconds: item.durationSeconds, artworkURL: item.artworkURL)
    }
}

/// Ссылка потока очереди. fromCache — из кэша пре-резолва: может не заиграть (403 после смены IP, срок вышел).
public struct StreamLink: Sendable, Equatable {
    public let url: URL
    /// Точная длительность (dur ссылки YouTube): по ней поток и кончается.
    public let durationSeconds: Double?
    public let fromCache: Bool
    /// План 19: Opus этого видео в хранилище байтов (свой движок); nil — только `url` для AVPlayer.
    public let bytes: ByteSource?
    public let provider: Provider?

    public init(url: URL, durationSeconds: Double?, fromCache: Bool = false, bytes: ByteSource? = nil,
                provider: Provider? = nil) {
        self.url = url
        self.durationSeconds = durationSeconds
        self.fromCache = fromCache
        self.bytes = bytes
        self.provider = provider
    }
}

/// Откуда плеер берёт ссылки потоков очереди: тот же путь, что у прослушки (`Listening`: StreamRouter, кэш).
/// Ошибка resolve — лучше `PlayerError.streamUnavailable` с причиной по-русски; другое плеер назовёт сам.
public struct StreamLinks {
    public enum YouTubeCachePolicy {
        case first, fallback, disabled
    }

    public var resolve: @MainActor (StreamRequest) async throws -> StreamLink
    public var resolveAhead: (@MainActor (StreamRequest) async throws -> StreamLink)?
    public var forget: @MainActor (StreamRequest) -> Void
    /// Пре-резолв: положить ссылку в кэш заранее, пока играет трек перед потоком (свой движок, план 10b), — стык
    /// потом берёт её из кэша (`resolve` → `fromCache`) и не ждёт сети. Ошибок не бросает: не вышло — `resolve` добудет сам.
    public var prefetch: @MainActor (StreamRequest) async -> Void
    public var youtubeCache: @MainActor (StreamRequest) -> YouTubeCachePolicy
    public var didUseYouTubeCache: @MainActor (StreamRequest) -> Void
    public var deferUntilStart: @MainActor (StreamRequest) -> Bool
    public var retryAtStart: @MainActor () -> Bool
    public var refreshYouTube: (@MainActor (String) async throws -> ByteLink)?

    public init(resolve: @escaping @MainActor (StreamRequest) async throws -> StreamLink,
                forget: @escaping @MainActor (StreamRequest) -> Void,
                prefetch: @escaping @MainActor (StreamRequest) async -> Void = { _ in },
                youtubeCache: @escaping @MainActor (StreamRequest) -> YouTubeCachePolicy = { _ in .first },
                didUseYouTubeCache: @escaping @MainActor (StreamRequest) -> Void = { _ in },
                deferUntilStart: @escaping @MainActor (StreamRequest) -> Bool = { _ in false },
                resolveAhead: (@MainActor (StreamRequest) async throws -> StreamLink)? = nil,
                retryAtStart: @escaping @MainActor () -> Bool = { false },
                refreshYouTube: (@MainActor (String) async throws -> ByteLink)? = nil) {
        self.resolve = resolve
        self.resolveAhead = resolveAhead
        self.forget = forget
        self.prefetch = prefetch
        self.youtubeCache = youtubeCache
        self.didUseYouTubeCache = didUseYouTubeCache
        self.deferUntilStart = deferUntilStart
        self.retryAtStart = retryAtStart
        self.refreshYouTube = refreshYouTube
    }
}

/// Элемент очереди плеера (план 16): трек библиотеки или поток. slot — место в очереди: один трек, поставленный
/// дважды, — два разных места (перемешивание и «следующим» различают их).
public struct QueueEntry: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case track(LibraryTrack)
        case stream(StreamRequest)
    }

    public let slot: UUID
    public let content: Content

    public init(_ content: Content, slot: UUID = UUID()) {
        self.content = content
        self.slot = slot
    }

    /// id трека библиотеки или потока (Candidate.id) — что играет, а не место в очереди.
    public var id: String {
        switch content {
        case .track(let track): track.id
        case .stream(let request): request.id
        }
    }

    public var title: String {
        switch content {
        case .track(let track): track.title
        case .stream(let request): request.title
        }
    }

    public var track: LibraryTrack? {
        if case .track(let track) = content { track } else { nil }
    }

    public var isStream: Bool {
        if case .stream = content { true } else { false }
    }

    public var supportsBeatAnalysis: Bool {
        switch content {
        case .track(let track): !track.isPodcast
        case .stream(let request): request.youtubeVideoID != nil
        }
    }

    /// YouTube videos on either side of the next three eligible transitions, in playback order.
    public static func videoIDsForBeatTransitions(in queue: [Self], from index: Int, repeatMode: RepeatMode,
                                                  isEligible: (Self, Self) -> Bool) -> [String] {
        guard queue.count > 1, queue.indices.contains(index), repeatMode != .one else { return [] }
        var result: [String] = []
        var seen: Set<String> = []
        var previousIndex = index
        for _ in 0..<3 {
            let nextIndex = (previousIndex + 1) % queue.count
            if nextIndex == 0, repeatMode != .all { break }
            let outgoing = queue[previousIndex]
            let incoming = queue[nextIndex]
            previousIndex = nextIndex
            guard outgoing.supportsBeatAnalysis, incoming.supportsBeatAnalysis,
                  isEligible(outgoing, incoming) else { continue }
            for entry in [outgoing, incoming] {
                if case .stream(let request) = entry.content, let videoID = request.youtubeVideoID,
                   seen.insert(videoID).inserted {
                    result.append(videoID)
                }
            }
        }
        return result
    }
}

extension NowPlayingInfo {
    /// Поток очереди: длительность — точная из ссылки, пока её нет — из поиска.
    init(request: StreamRequest, exactDuration: Double?) {
        self.init(id: request.id, title: request.title, artist: request.artist, album: request.album,
                  durationSeconds: exactDuration ?? request.durationSeconds,
                  artwork: request.artworkURL.map { .remote($0) } ?? .none, isStream: true)
    }
}

extension StreamRequest {
    /// id видео YouTube из `youtube:<videoId>`; другой источник — nil (его поток играет AVQueuePlayer).
    var youtubeVideoID: String? {
        id.hasPrefix("youtube:") ? String(id.dropFirst("youtube:".count)) : nil
    }
}
