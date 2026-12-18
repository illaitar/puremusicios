import Core
import Foundation

/// Гостевой каталог и поток веб-плеера. Идентификатор трека устойчив, ссылка выдаётся перед запуском.
public struct ZaycevSource: OfferSource {
    public var provider: Provider { .zaycev }
    private static let api = URL(string: "https://zaycev.net/api/external/")!
    private let transport: HTTPTransport

    public init(transport: @escaping HTTPTransport = HTTPGet.urlSession) {
        self.transport = transport
    }

    public func searchOffers(_ query: String) async throws -> [SourceOffer] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let url = Self.api.appending(path: "pages/search/tracks").appending(queryItems: [
            URLQueryItem(name: "q", value: query), URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "limit", value: "10"),
        ])
        let catalog: Catalog = try await fetch(HTTPGet.request(url))
        return catalog.trackIds.compactMap { id in
            let key = String(id)
            guard id > 0, let row = catalog.tracksInfo[key], row.playbackEnabled,
                !row.track.isEmpty, let seconds = row.duration.flatMap(Self.seconds)
            else { return nil }
            let candidate = Candidate(
                provider: .zaycev, providerID: key, title: row.track, artist: row.artistName,
                album: nil, durationSeconds: seconds, thumbnailURL: row.imageJpg,
                contentMark: row.explicit == true ? .explicit : nil)
            let quality = SourceQuality(
                codec: .mp3, kbps: max(0, row.bitrate ?? 0), approximate: true)
            return SourceOffer(candidate: candidate, saveQuality: nil, streamQuality: quality)
        }
    }

    public func playableStream(providerID: String) async throws -> PlayableStream {
        guard let id = Int(providerID), id > 0 else { throw SourceAccessError.gone(.zaycev) }
        var check = HTTPGet.request(Self.api.appending(path: "track/filezmeta"))
        check.httpMethod = "POST"
        check.setValue("application/json", forHTTPHeaderField: "Content-Type")
        check.httpBody = try JSONEncoder().encode(AvailabilityRequest(trackIds: [id]))
        let availability: Availability = try await fetch(check)
        guard let key = availability.tracks.first(where: { $0.id == id })?.streaming,
            key.range(of: #"^[A-Za-z0-9_=-]+$"#, options: .regularExpression) != nil
        else { throw SourceAccessError.notStreamable(.zaycev) }

        let response: Stream = try await fetch(
            HTTPGet.request(Self.api.appending(path: "track/play").appending(component: key)))
        guard let url = response.url, url.scheme == "https", url.user == nil, url.password == nil,
            let host = url.host, host == "zaycev.net" || host.hasSuffix(".zaycev.net")
        else { throw SourceAccessError.notStreamable(.zaycev) }
        return PlayableStream(url: url, durationSeconds: response.duration)
    }

    public func resolve(providerID: String) async throws -> ResolvedStream {
        throw SourceAccessError.downloadNotAllowed(.zaycev)
    }

    private func fetch<Value: Decodable>(_ request: URLRequest) async throws -> Value {
        let (data, response) = try await transport(request)
        try HTTPGet.check((response as? HTTPURLResponse)?.statusCode ?? 0, provider: .zaycev)
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch is DecodingError {
            throw SourceAccessError.badResponse(.zaycev, "неизвестный формат каталога или потока")
        }
    }

    private static func seconds(_ duration: String) -> Int? {
        let parts = duration.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count),
            parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count, values[0] >= 0,
            values.dropFirst().allSatisfy({ (0...59).contains($0) })
        else { return nil }
        let seconds = values.reduce(0) { $0 * 60 + $1 }
        return seconds > 0 ? seconds : nil
    }

    private struct Catalog: Decodable {
        let trackIds: [Int]
        let tracksInfo: [String: Track]
    }

    private struct Track: Decodable {
        let track: String
        let artistName: String?
        let duration: String?
        let playbackEnabled: Bool
        let bitrate: Int?
        let imageJpg: URL?
        let explicit: Bool?
    }

    private struct AvailabilityRequest: Encodable {
        let trackIds: [Int]
        let subscription = false
    }

    private struct Availability: Decodable {
        struct Entry: Decodable {
            let id: Int
            let streaming: String?
        }
        let tracks: [Entry]
    }

    private struct Stream: Decodable {
        let url: URL?
        let duration: Double?
    }
}
