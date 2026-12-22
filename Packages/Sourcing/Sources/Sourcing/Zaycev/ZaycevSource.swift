import Core
import Foundation

/// Гостевой каталог, поток и разрешённые площадкой файлы. Аудиоссылки выдаются перед использованием.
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
            guard id > 0, let row = catalog.tracksInfo[key],
                row.playbackEnabled || row.downloadEnabled == true,
                !row.track.isEmpty, let seconds = row.duration.flatMap(Self.seconds)
            else { return nil }
            let candidate = Candidate(
                provider: .zaycev, providerID: key, title: row.track, artist: row.artistName,
                album: nil, durationSeconds: seconds, thumbnailURL: row.imageJpg,
                contentMark: row.explicit == true ? .explicit : nil)
            let quality = SourceQuality(
                codec: .mp3, kbps: max(0, row.bitrate ?? 0), approximate: true)
            return SourceOffer(
                candidate: candidate, saveQuality: row.downloadEnabled == true ? quality : nil,
                streamQuality: row.playbackEnabled ? quality : nil)
        }
    }

    public func playableStream(providerID: String) async throws -> PlayableStream {
        let id = try Self.trackID(providerID)
        let entry = try await availability(for: id)
        guard let key = Self.locator(entry?.streaming)
        else { throw SourceAccessError.notStreamable(.zaycev) }

        let response: Stream = try await fetch(
            HTTPGet.request(Self.api.appending(path: "track/play").appending(component: key)))
        guard let url = response.url, Self.isMediaURL(url) else {
            throw SourceAccessError.notStreamable(.zaycev)
        }
        return PlayableStream(url: url, durationSeconds: response.duration)
    }

    public func resolve(providerID: String) async throws -> ResolvedStream {
        let id = try Self.trackID(providerID)
        let entry = try await availability(for: id)
        guard let key = Self.locator(entry?.download) else {
            throw SourceAccessError.downloadNotAllowed(.zaycev)
        }

        let details: TrackDetails = try await fetch(
            Self.jsonRequest("track/tracks/info", body: TrackDetailsRequest(tracksList: [id])))
        guard let row = details.tracksInfo[String(id)], row.downloadEnabled == true,
            let duration = row.duration.flatMap(Self.seconds)
        else { throw SourceAccessError.downloadNotAllowed(.zaycev) }

        let data = try await requestData(
            HTTPGet.request(Self.api.appending(path: "track/download").appending(component: key)))
        let link = String(decoding: data, as: UTF8.self).trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard let url = URL(string: link), Self.isMediaURL(url, allowsDownloadCDN: true) else {
            throw SourceAccessError.badResponse(.zaycev, "некорректная ссылка для скачивания")
        }
        let source = SourceInfo(
            codec: .mp3, container: .mp3, kbps: max(0, row.bitrate ?? 0),
            lossless: false, sampleRate: 0)
        return ResolvedStream(
            url: url, source: source, formatID: "mp3", contentLength: nil,
            durationSeconds: Double(duration), fileExtension: "mp3")
    }

    private func availability(for id: Int) async throws -> Availability.Entry? {
        let availability: Availability = try await fetch(
            Self.jsonRequest("track/filezmeta", body: AvailabilityRequest(trackIds: [id])))
        return availability.tracks.first { $0.id == id }
    }

    private static func jsonRequest(_ path: String, body: some Encodable) throws -> URLRequest {
        var request = HTTPGet.request(api.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private static func trackID(_ providerID: String) throws -> Int {
        guard let id = Int(providerID), id > 0 else { throw SourceAccessError.gone(.zaycev) }
        return id
    }

    private static func locator(_ value: String?) -> String? {
        guard let value, value.range(of: #"^[A-Za-z0-9_=-]+$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    private static func isMediaURL(_ url: URL, allowsDownloadCDN: Bool = false) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, let host = url.host
        else { return false }
        return host == "zaycev.net" || host.hasSuffix(".zaycev.net")
            || (allowsDownloadCDN
                && (host == "zaycev.cdn.zerocdn.com" || host == "zaycev.wasp.zerocdn.com"))
    }

    private func fetch<Value: Decodable>(_ request: URLRequest) async throws -> Value {
        let data = try await requestData(request)
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch is DecodingError {
            throw SourceAccessError.badResponse(.zaycev, "неизвестный формат каталога или потока")
        }
    }

    private func requestData(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 423 { throw SourceAccessError.downloadNotAllowed(.zaycev) }
        try HTTPGet.check(status, provider: .zaycev)
        return data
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
        let downloadEnabled: Bool?
        let bitrate: Int?
        let imageJpg: URL?
        let explicit: Bool?
    }

    private struct TrackDetailsRequest: Encodable {
        let tracksList: [Int]
        let source = "search"
    }

    private struct TrackDetails: Decodable {
        let tracksInfo: [String: Track]
    }

    private struct AvailabilityRequest: Encodable {
        let trackIds: [Int]
        let subscription = false
    }

    private struct Availability: Decodable {
        struct Entry: Decodable {
            let id: Int
            let streaming: String?
            let download: String?
        }
        let tracks: [Entry]
    }

    private struct Stream: Decodable {
        let url: URL?
        let duration: Double?
    }
}
