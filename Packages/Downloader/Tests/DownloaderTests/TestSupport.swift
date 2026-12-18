import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import Core
import Library
import Recognizer
import Sourcing
@testable import Downloader

/// Потокобезопасный список: что пришло в замыкания @Sendable.
final class Recorder<T: Sendable>: Sendable {
    private let items = Mutex<[T]>([])
    func append(_ item: T) { items.withLock { $0.append(item) } }
    var all: [T] { items.withLock { $0 } }
}

extension Recorder where T == URL {
    /// Значения параметра range в запросах фейкового сервера (nil — запрос без range).
    var ranges: [String?] {
        all.map { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "range" }?.value
        }
    }
}

/// Фейковый googlevideo: отдаёт куски `data` по параметру range=a-b (без него — всё).
/// Какой статус настоящий googlevideo даёт на `&range=` (200 или 206), не подтверждено, поэтому
/// fetcher принимает оба, а тесты гоняют оба через rangedStatus. status перекрывает всё (ошибки).
/// emptyFrom: начиная с этого смещения отдаёт пустое тело (обрыв).
func rangeServer(_ data: Data, log: Recorder<URL> = Recorder(), status: Int? = nil,
                 rangedStatus: Int = 206, emptyFrom: Int? = nil) -> StreamFetcher.Transport {
    { request in
        let url = request.url!
        log.append(url)
        let range = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "range" }?.value
        let response = HTTPURLResponse(url: url, statusCode: status ?? (range == nil ? 200 : rangedStatus),
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        guard let range else { return (data, response) }
        let bounds = range.split(separator: "-").compactMap { Int($0) }
        let lower = bounds[0]
        let upper = min(bounds[1], data.count - 1)
        if let emptyFrom, lower >= emptyFrom { return (Data(), response) }
        return (data.subdata(in: lower..<(upper + 1)), response)
    }
}

extension ResolvedStream {
    static func test(length: Int64?, duration: Double? = 10.0) -> ResolvedStream {
        let clen = length.map { "&clen=\($0)" } ?? ""
        return ResolvedStream(
            url: URL(string: "https://rr1---sn-test.googlevideo.com/videoplayback?itag=251\(clen)&sig=AB%3DCD")!,
            source: SourceInfo(codec: .opus, container: .webm, kbps: 137, lossless: false, sampleRate: 48_000),
            formatID: "251", contentLength: length, durationSeconds: duration, fileExtension: "webm")
    }
}

func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "dl-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Фикстуры плана 01 лежат в пакете Packer; берём их по пути от этого файла, без копий.
enum PackerFixture {
    static func url(_ name: String) -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()   // DownloaderTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // Downloader
            .deletingLastPathComponent()   // Packages
            .appending(path: "Packer/Tests/PackerTests/Fixtures/\(name)")
    }
}

struct FakeSource: MusicSource {
    var stream: ResolvedStream?
    var error: SourceError?
    var provider: Provider { .youtube }
    func search(_ query: String) async throws -> [Candidate] { [] }
    func resolve(providerID: String) async throws -> ResolvedStream {
        if let error { throw error }
        return stream!
    }
}

/// Источник, который считает вызовы resolve и отвечает не сразу.
struct CountingSource: MusicSource {
    var stream: ResolvedStream?
    var error: SourceError?
    var delay: Double = 0.3
    let calls = Recorder<String>()
    var provider: Provider { .youtube }
    func search(_ query: String) async throws -> [Candidate] { [] }
    func resolve(providerID: String) async throws -> ResolvedStream {
        calls.append(providerID)
        try await Task.sleep(for: .seconds(delay))
        if let error { throw error }
        return stream!
    }
}

/// resolve не возвращается никогда и не реагирует на отмену (как зависший YouTubeKit).
struct HangingSource: MusicSource {
    var provider: Provider { .youtube }
    func search(_ query: String) async throws -> [Candidate] { [] }
    func resolve(providerID: String) async throws -> ResolvedStream {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        throw SourceError.youtubeNoAudioStream
    }
}

/// Зависает только на одном providerID, остальные отдаёт сразу.
struct SelectivelyHangingSource: MusicSource {
    let hangingID: String
    let stream: ResolvedStream
    var provider: Provider { .youtube }
    func search(_ query: String) async throws -> [Candidate] { [] }
    func resolve(providerID: String) async throws -> ResolvedStream {
        if providerID == hangingID {
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
        return stream
    }
}

extension Candidate {
    static let kino = Candidate(provider: .youtube, providerID: "xK3pQ9mZ2aB", title: "Звезда по имени Солнце",
                                artist: "Кино", album: "Звезда по имени Солнце", durationSeconds: 10,
                                thumbnailURL: URL(string: "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj"))
}

/// Красный квадрат PNG — «миниатюра YouTube».
func redPNG(side: Int = 64) -> Data {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

func imageServer(_ data: Data) -> StreamFetcher.Transport {
    { request in (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) }
}

/// Очередь над временной библиотекой; сырой файл отдаёт фейковый googlevideo.
/// maxConcurrent — потолок одновременных сохранений; afterPack — крючок между упаковкой и проверкой отмены.
func makeQueue(raw: Data, stream: ResolvedStream? = nil, error: SourceError? = nil,
               source: (any MusicSource)? = nil,
               resolveTimeout: Double = DownloadQueue.resolveTimeoutSeconds,
               maxConcurrent: Int = DownloadQueue.defaultMaxConcurrent,
               fetcher: StreamFetcher? = nil,
               afterPack: @escaping @Sendable () async -> Void = {},
               thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { .nominal })
    throws -> (DownloadQueue, LibraryStore) {
    let root = FileManager.default.temporaryDirectory.appending(path: "queue-\(UUID().uuidString)", directoryHint: .isDirectory)
    let store = try LibraryStore(paths: StoragePaths(root: root))
    let queue = DownloadQueue(source: source ?? FakeSource(stream: stream ?? .test(length: Int64(raw.count)), error: error),
                              store: store, covers: CoverStore(paths: store.paths),
                              fetcher: fetcher ?? StreamFetcher(transport: rangeServer(raw)),
                              imageTransport: imageServer(redPNG()),
                              step: .default,
                              resolveTimeout: resolveTimeout,
                              maxConcurrent: maxConcurrent,
                              afterPack: afterPack, thermalState: thermalState)
    return (queue, store)
}

func collect(_ stream: AsyncStream<DownloadState>) async -> [DownloadState] {
    var states: [DownloadState] = []
    for await state in stream { states.append(state) }
    return states
}

func files(in dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)).sorted()
}

/// Фейковый googlevideo, который отдаёт тело порциями по pieceBytes (как сеть), по параметру range=a-b.
/// rangedStatus — статус на запрос с range; body перекрывает тело ответа (ошибки длины).
func streamingRangeServer(_ data: Data, pieceBytes: Int, log: Recorder<URL> = Recorder(), rangedStatus: Int = 206,
                          body: (@Sendable (Data) -> Data)? = nil) -> StreamFetcher.StreamingTransport {
    { request in
        let url = request.url!
        log.append(url)
        let range = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "range" }?.value
        let response = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : rangedStatus,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        var slice = data
        if let range {
            let bounds = range.split(separator: "-").compactMap { Int($0) }
            slice = data.subdata(in: bounds[0]..<(min(bounds[1], data.count - 1) + 1))
        }
        if let body { slice = body(slice) }
        let pieces = stride(from: 0, to: slice.count, by: pieceBytes).map {
            slice.subdata(in: $0..<min($0 + pieceBytes, slice.count))
        }
        return (AsyncThrowingStream { continuation in
            for piece in pieces { continuation.yield(piece) }
            continuation.finish()
        }, response)
    }
}
