#if DEBUG
import AVFoundation
import Core
import Foundation
import Network
import Packer
import UIKit
import YouTubeKit

/// Журнал S4: строки копятся для экрана и сразу дописываются в Documents/s4-log.txt,
/// чтобы прогон без человека (`-runS4`) можно было прочитать даже на полпути.
final class S4Log: @unchecked Sendable {
    static var fileURL: URL { URL.documentsDirectory.appending(path: "s4-log.txt") }

    private let lock = NSLock()
    private var collected: [String] = []
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void = { _ in }) {
        self.onLine = onLine
        try? Data().write(to: Self.fileURL)
    }

    func callAsFunction(_ line: String) {
        lock.lock()
        collected.append(line)
        if let handle = try? FileHandle(forWritingTo: Self.fileURL) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
        lock.unlock()
        print("S4 \(line)")
        onLine(line)
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}

enum S4Error: Error, CustomStringConvertible {
    case noAudioStream([String])
    case unsupportedStream(String)
    case http(Int, String)
    case emptyChunk(Int64)
    case timeout(String)

    var description: String {
        switch self {
        case .noAudioStream(let seen): "нет аудиопотока (видны itag: \(seen.joined(separator: ", ")))"
        case .unsupportedStream(let what): "неподдерживаемый поток: \(what)"
        case .http(let code, let what): "HTTP \(code) на \(what)"
        case .emptyChunk(let offset): "пустой или неполный кусок на смещении \(offset)"
        case .timeout(let what): "таймаут: \(what)"
        }
    }
}

/// S4: телефон сам разрешает YouTube через YouTubeKit, качает звук, пакует Packer'ом и играет.
enum S4Runs {
    /// Полный путь (resolve → загрузка → pack → проверка игры) на двух разных видео.
    static let fullIDs = ["dQw4w9WgXcQ", "fJ9rUzIMcZQ"]   // Rick Astley 3:33, Queen 5:59

    /// Критерий спеки §9: ≥ 18 из 20 видео отдают 251 или 140.
    static let sweepIDs = [
        "dQw4w9WgXcQ", "kJQP7kiw5Fk", "JGwWNGJdvx8", "fJ9rUzIMcZQ", "9bZkp7q19f0",
        "OPf0YbXqDm0", "hTWKbfoikeg", "RgKAFK5djSk", "60ItHLz5WEA", "YQHsXMglC9A",
        "CevxZvSJLk8", "09R8_2nJtjg", "pRpeEdMmmQ0", "lp-EO5I60KA", "hT_nvWreIhg",
        "e-ORhEE9VVg", "1G4isv_Fylg", "djV11Xbc914", "btPJPFnesV4", "Zi_XLOBDo_Y",
    ]

    /// googlevideo отдаёт первые сотни КБ запроса быстро, потом режет поток до ~1× реального времени
    /// (замер: один запрос 15 КБ/с, куски по 256 КБ 60–90 КБ/с). Поэтому мелкие куски и параллельно.
    static let chunkBytes: Int64 = 512 * 1024
    static let parallelChunks = 4
    static let resolveTimeout: Double = 120
    static let reachTimeout: Double = 20
    static let downloadTimeout: Double = 300

    struct VideoResult: Sendable {
        var pass: Bool
        var playable: URL?
    }

    // MARK: - Прогон шлюза

    static func gate(log: S4Log) async -> LabRuns.Outcome {
        let started = ContinuousClock.now
        let device = await deviceLabel()
        let network = await networkLabel()
        log("S4: YouTubeKit 0.4.12 · \(device) · сеть: \(network)")
        let google = await reach("https://www.google.com/generate_204")
        log("  связь: \(google.line)")
        guard google.ok else {
            log("S4 ✗ FAIL: нет интернета (google.com не ответил за \(Int(reachTimeout)) с) — проверь Wi-Fi/VPN и нажми S4 снова")
            log("S4 DONE")
            return LabRuns.Outcome(lines: log.lines, playable: [])
        }
        let youtube = await reach("https://www.youtube.com/generate_204")
        log("  связь: \(youtube.line)")
        guard youtube.ok else {
            log("S4 ✗ FAIL: youtube.com недоступен из этой сети (google.com отвечает) — нужен VPN или другая сеть")
            log("S4 DONE")
            return LabRuns.Outcome(lines: log.lines, playable: [])
        }
        log("  watch-страница: \(await reach("https://www.youtube.com/watch?v=\(fullIDs[0])").line)")
        var playable: [URL] = []
        var fullPass = 0
        for id in fullIDs {
            let r = await s4(videoID: id, log: log)
            if r.pass { fullPass += 1 }
            if let url = r.playable { playable.append(url) }
        }
        let sweepPass = await sweep(log: log)
        let pass = fullPass == fullIDs.count && sweepPass >= 18
        log("S4 итог: полный путь \(fullPass)/\(fullIDs.count), отдают 251/140: \(sweepPass)/\(sweepIDs.count), \(LabRuns.f(seconds(since: started))) с")
        log(pass ? "S4 ✓ PASS" : "S4 ✗ FAIL")
        log("S4 DONE")
        return LabRuns.Outcome(lines: log.lines, playable: playable)
    }

    /// Одно видео целиком: resolve → itag 251 (или лучший аудиопоток) → загрузка → Packer → проверка игры.
    static func s4(videoID: String, log: S4Log) async -> VideoResult {
        log("— \(videoID)")
        log("  resolve… (потолок \(Int(resolveTimeout)) с)")
        do {
            var t = ContinuousClock.now
            let streams = try await resolve(videoID)
            let resolveSeconds = seconds(since: t)
            guard let picked = pick(streams) else {
                throw S4Error.noAudioStream(streams.compactMap { itag(of: $0).map(String.init) })
            }
            let audioOnly = streams.filterAudioOnly().compactMap { itag(of: $0) }.map(String.init)
            log("  resolve \(LabRuns.f(resolveSeconds, 2)) с: \(streams.count) потоков, аудио itag [\(audioOnly.joined(separator: ", "))]")
            log(picked.fallback
                ? "  ⚠︎ 251 нет, беру лучший аудиопоток: itag \(picked.itagLabel) \(picked.describe)"
                : "  itag 251 \(picked.describe)")

            try await picked.stream.waitUntilAvailable()
            log("  загрузка… (куски \(chunkBytes / 1024) КБ × \(parallelChunks) параллельно)")
            let raw = FileManager.default.temporaryDirectory.appending(path: "s4-\(videoID).\(picked.rawExtension)")
            t = ContinuousClock.now
            let streamURL = picked.stream.url
            let bytes = try await deadline(downloadTimeout, "загрузка") { try await download(streamURL, to: raw) }
            let dl = seconds(since: t)
            log("  загрузка: \(bytes) Б за \(LabRuns.f(dl, 2)) с (\(LabRuns.f(Double(bytes) / 1024 / max(dl, 0.001), 0)) КБ/с)")

            let info = try sourceInfo(picked, bytes: bytes)
            let plan = PackDecision.decide(source: info, step: .default)
            log("  SourceInfo: \(info.codec.rawValue)/\(info.container.rawValue) \(info.kbps) kbps \(info.sampleRate) Гц → план \(plan)")
            t = ContinuousClock.now
            let base = LabRuns.workDir.appending(path: "s4-\(videoID)")
            let packed = try Packer().pack(raw: raw, source: info, step: .default, outputBase: base)
            let packSeconds = seconds(since: t)
            try? FileManager.default.removeItem(at: raw)
            let delta = picked.approxSeconds.map { packed.durationSeconds - $0 }
            log("  pack \(packed.plan) за \(LabRuns.f(packSeconds, 2)) с: \(LabRuns.f(packed.durationSeconds, 3)) с"
                + (delta.map { " (Δ к dur YouTube \(LabRuns.f($0 * 1000, 0)) мс)" } ?? "")
                + ", \(packed.kbps) kbps, \(packed.sizeBytes) Б, \(packed.codec.rawValue)")
            log("  громкость \(packed.loudnessLUFS.map { LabRuns.f($0) } ?? "—") LUFS, пик \(LabRuns.f(packed.peakDBFS)) dBFS, усиление \(LabRuns.f(packed.gainDB)) дБ")

            let played = await probePlayback(packed.url)
            log("  AVPlayer (без звука): \(played.status), прошло \(LabRuns.f(played.seconds, 2)) с")
            let pass = played.seconds >= 1.0
            log(pass ? "  ✓ \(videoID) PASS" : "  ✗ \(videoID) FAIL: AVPlayer не играет")
            return VideoResult(pass: pass, playable: packed.url)
        } catch {
            log("  ✗ \(videoID) FAIL: \(describe(error))")
            return VideoResult(pass: false, playable: nil)
        }
    }

    /// Критерий спеки: видео отдаёт 251 или 140. «Отдаёт» = поток разрешился и первые 64 КБ скачались.
    static func sweep(log: S4Log) async -> Int {
        log("— 20 видео: отдают 251 или 140")
        var ok = 0
        for id in sweepIDs {
            let t = ContinuousClock.now
            do {
                let streams = try await resolve(id)
                let has251 = streams.stream(withITag: 251)
                let has140 = streams.stream(withITag: 140)
                guard let probe = has251 ?? has140 else {
                    let audio = streams.filterAudioOnly().compactMap { itag(of: $0) }.map(String.init)
                    log("  ✗ \(id): нет 251/140, аудио [\(audio.joined(separator: ", "))]")
                    continue
                }
                try await probe.waitUntilAvailable()
                let got = try await fetchRange(probe.url, from: 0, to: 65_535)
                ok += 1
                log("  ✓ \(id): 251 \(has251 == nil ? "нет" : "есть"), 140 \(has140 == nil ? "нет" : "есть"), проба \(got.count) Б, \(LabRuns.f(seconds(since: t), 2)) с")
            } catch {
                log("  ✗ \(id): \(describe(error))")
            }
        }
        return ok
    }

    // MARK: - Выбор потока

    struct Picked: Sendable {
        let stream: YouTubeKit.Stream
        let itag: Int?
        let fallback: Bool

        var itagLabel: String { itag.map(String.init) ?? "?" }
        var kbps: Int? { (stream.averageBitrate ?? stream.bitrate).map { Int((Double($0) / 1000).rounded()) } }
        var approxSeconds: Double? { query(stream.url, "dur").flatMap(Double.init) }
        var contentLength: Int64? { query(stream.url, "clen").flatMap { Int64($0) } }
        var rawExtension: String { stream.fileExtension == .unknown ? "bin" : stream.fileExtension.rawValue }

        var describe: String {
            let codec = stream.audioCodec.map { "\($0)" } ?? "?"
            return "\(codec)/\(stream.fileExtension.rawValue), \(kbps.map { "\($0) kbps" } ?? "? kbps"), "
                + "dur \(approxSeconds.map { LabRuns.f($0, 3) } ?? "?") с, clen \(contentLength.map(String.init) ?? "?") Б"
        }
    }

    static func pick(_ streams: [YouTubeKit.Stream]) -> Picked? {
        if let s = streams.stream(withITag: 251) {
            return Picked(stream: s, itag: 251, fallback: false)
        }
        // Запасной путь: лучший аудиопоток, Opus/WebM впереди AAC/m4a при равном битрейте.
        let audio = streams.filterAudioOnly().filter { isOpus($0) || isAAC($0) }
        let best = audio.max { a, b in
            let ka = (a.averageBitrate ?? a.bitrate ?? 0, isOpus(a) ? 1 : 0)
            let kb = (b.averageBitrate ?? b.bitrate ?? 0, isOpus(b) ? 1 : 0)
            return ka < kb
        }
        return best.map { Picked(stream: $0, itag: itag(of: $0), fallback: true) }
    }

    static func isOpus(_ s: YouTubeKit.Stream) -> Bool {
        if case .some(.opus) = s.audioCodec { true } else { false }
    }

    static func isAAC(_ s: YouTubeKit.Stream) -> Bool {
        if case .some(.mp4a) = s.audioCodec { true } else { false }
    }

    static func sourceInfo(_ p: Picked, bytes: Int64) throws -> SourceInfo {
        let measured = p.approxSeconds.map { Int((Double(bytes) * 8 / $0 / 1000).rounded()) }
        guard let kbps = p.kbps ?? measured else { throw S4Error.unsupportedStream("нет битрейта") }
        let ext = p.stream.fileExtension
        if isOpus(p.stream), ext == .webm {
            return SourceInfo(codec: .opus, container: .webm, kbps: kbps, lossless: false, sampleRate: 48_000)
        }
        if isAAC(p.stream), ext == .m4a || ext == .mp4 {
            return SourceInfo(codec: .aac, container: .mp4, kbps: kbps, lossless: false, sampleRate: 44_100)
        }
        throw S4Error.unsupportedStream("\(p.stream.audioCodec.map { "\($0)" } ?? "?") в \(ext.rawValue)")
    }

    /// Номер itag публично не виден (ITag.itag internal), но он всегда есть в URL googlevideo.
    static func itag(of stream: YouTubeKit.Stream) -> Int? {
        query(stream.url, "itag").flatMap { Int($0) }
    }

    static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    // MARK: - Загрузка

    /// resolve с потолком по времени: на медленной сети YouTubeKit может висеть минутами (watch-страница + base.js).
    static func resolve(_ videoID: String) async throws -> [YouTubeKit.Stream] {
        try await deadline(resolveTimeout, "resolve") { try await YouTube(videoID: videoID).streams }
    }

    /// Жёсткий потолок по времени: timeoutInterval у URLRequest — это таймаут простоя, а не всего запроса.
    /// Не TaskGroup: группа ждёт отменённую задачу, а синхронный JS-решатель YouTubeKit (JavaScriptCore)
    /// отмену не слышит. Здесь по таймауту сразу бросаем ошибку, а зависшая работа доживает сама.
    static func deadline<T: Sendable>(_ seconds: Double, _ what: String,
                                      _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = ResumeOnce<T>()
        return try await withCheckedThrowingContinuation { continuation in
            once.arm(continuation)
            let worker = Task {
                do { once.resume(.success(try await work())) } catch { once.resume(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                worker.cancel()
                once.resume(.failure(S4Error.timeout("\(what) \(Int(seconds)) с")))
            }
        }
    }

    final class ResumeOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?

        func arm(_ c: CheckedContinuation<T, Error>) { lock.withLock { continuation = c } }

        func resume(_ result: Swift.Result<T, Error>) {
            let c: CheckedContinuation<T, Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            c?.resume(with: result)
        }
    }

    /// Кусками по 512 КБ через параметр `range=` (как yt-dlp), по 4 запроса одновременно, до 3 попыток на кусок.
    static func download(_ url: URL, to file: URL) async throws -> Int64 {
        guard let total = query(url, "clen").flatMap({ Int64($0) }), total > 0 else {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 60))
            try check(response, "целый файл")
            try data.write(to: file)
            return Int64(data.count)
        }
        let starts = Array(stride(from: Int64(0), to: total, by: Int(chunkBytes)))
        var parts = [Int: Data]()
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var next = 0
            func launch() {
                guard next < starts.count else { return }
                let index = next
                let from = starts[index]
                let to = min(from + chunkBytes, total) - 1
                next += 1
                group.addTask { (index, try await fetchRangeRetrying(url, from: from, to: to)) }
            }
            for _ in 0..<parallelChunks { launch() }
            while let (index, data) = try await group.next() {
                parts[index] = data
                launch()
            }
        }
        var joined = Data(capacity: Int(total))
        for index in starts.indices {
            guard let part = parts[index], !part.isEmpty else { throw S4Error.emptyChunk(starts[index]) }
            joined.append(part)
        }
        try joined.write(to: file)
        return Int64(joined.count)
    }

    static func fetchRangeRetrying(_ url: URL, from: Int64, to: Int64) async throws -> Data {
        var lastError: Error = S4Error.emptyChunk(from)
        for _ in 0..<3 {
            do {
                let data = try await fetchRange(url, from: from, to: to)
                if Int64(data.count) == to - from + 1 { return data }
                lastError = S4Error.emptyChunk(from)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    static func fetchRange(_ url: URL, from: Int64, to: Int64) async throws -> Data {
        // Строкой, а не через URLQueryItem: так подпись и n-параметр не перекодируются.
        guard let ranged = URL(string: url.absoluteString + "&range=\(from)-\(to)") else {
            throw S4Error.unsupportedStream("URL")
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: ranged, timeoutInterval: 60))
        try check(response, "range=\(from)-\(to)")
        return data
    }

    /// Коротко и без URL: в userInfo у NSURLError лежит подписанный адрес googlevideo с IP.
    static func describe(_ error: Error) -> String {
        if error is S4Error { return "\(error)" }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "\(ns.domain) \(ns.code) \(ns.localizedDescription)" }
        return "\(error)"
    }

    static func check(_ response: URLResponse, _ what: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else { throw S4Error.http(http.statusCode, what) }
    }

    // MARK: - Проверка игры

    /// Играет CAF без звука ~2 с и смотрит, сдвинулось ли время: доказательство «AVPlayer играет» без человека.
    @MainActor static func probePlayback(_ url: URL) async -> (status: String, seconds: Double) {
        let player = AVPlayer(url: url)
        player.volume = 0
        player.play()
        try? await Task.sleep(for: .seconds(2.5))
        let seconds = player.currentTime().seconds
        let status: String = switch player.currentItem?.status {
        case .readyToPlay: "readyToPlay"
        case .failed: "failed \(player.currentItem?.error.map { "\($0)" } ?? "")"
        default: "unknown"
        }
        player.pause()
        return (status, seconds.isFinite ? seconds : 0)
    }

    // MARK: - Окружение

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    @MainActor static func deviceLabel() -> String {
        #if targetEnvironment(simulator)
        let kind = "симулятор"
        #else
        let kind = "устройство"
        #endif
        return "\(kind) \(UIDevice.current.model) iOS \(UIDevice.current.systemVersion)"
    }

    /// Быстрая проверка доступности: код ответа и время, без тела.
    static func reach(_ address: String) async -> (ok: Bool, line: String) {
        guard let url = URL(string: address), let host = url.host() else { return (false, address) }
        let t = ContinuousClock.now
        do {
            let (data, response) = try await deadline(reachTimeout, host) {
                try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return ((200..<400).contains(code), "\(host) \(code), \(data.count) Б за \(LabRuns.f(seconds(since: t), 2)) с")
        } catch {
            return (false, "\(host) ✗ \(describe(error)) за \(LabRuns.f(seconds(since: t), 2)) с")
        }
    }

    /// Wi-Fi или сотовая: критерий спеки требует обе сети.
    static func networkLabel() async -> String {
        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
        }
        let once = Once()
        return await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                let label: String
                if path.status != .satisfied { label = "нет сети" }
                else if path.usesInterfaceType(.wifi) { label = "Wi-Fi" }
                else if path.usesInterfaceType(.cellular) { label = "сотовая" }
                else if path.usesInterfaceType(.wiredEthernet) { label = "проводная (Mac)" }
                else { label = "другая" }
                continuation.resume(returning: label)
                monitor.cancel()
            }
            monitor.start(queue: .global())
        }
    }
}
#endif
