#if DEBUG
import AVFoundation
import Foundation
import UIKit
import SwiftUI
import Core
import Downloader
import Library
import Recognizer

/// Демо-библиотека для скриншотов в Симуляторе (только Debug; в Release этого файла нет).
/// Аргументы запуска:
/// - `-NDemoLibrary YES` — в пустую библиотеку кладутся 10 треков (почти тишина, по 40–100 с) с однотонными
///   обложками; все — в «Мне нравится», шесть — в плейлист «Демо: в дорогу». Через обычный импорт файлов.
/// - `-NDemoOpen liked|playlist|tracks` — открыть этот экран «Моё»; `-NDemoOpen home` — вкладку «Главная» (карточка «Моя волна»).
/// - `-NDemoPlay <номер>` — играть «Мне нравится» с этого трека (с нуля); `-NDemoSeek 0.4` — перемотать на долю.
/// - `-NDemoPause YES` — сразу пауза (строка «на паузе»).
/// - `-NDemoBeat YES` — вместо почти тишины тихий бит (бочка −30 dBFS): по 4 с бочка на каждую долю 120 BPM с хэтами
///   на восьмых, потом 4 с хэтов и громкого «голоса» (400–900 Гц) без баса — карточка «Моя волна» и «живая обложка»
///   должны толкаться на бочке и стоять на голосе и хэтах. Только для новой демо-библиотеки (пустой).
/// - `-NDemoNowPlaying YES` — после старта трека открыть «Сейчас играет».
/// - `-NDemoCollection YES` (с `-NDemoLibrary YES`, при первом заполнении) — чтобы в «Моё» были все разделы: выдуманные
///   прослушивания демо-треков в этом году (и немного — в прошлом, для ▲ ▼), второй плейлист «Демо: вечер»,
///   демо-подкаст и одна строка «Распознанного». Всё помечено «Демо».
/// - `-NDemoMineScroll liked|year|artists|more` — прокрутить корень «Моё» к разделу (скриншоты без жестов).
/// - `-NDemoEdit <текст>` — «Информация» первого трека «Мне нравится» сразу в правке, в поле исполнителя — текст
///   (подсказки исполнителей без жестов). Каталоги в Симуляторе выключать аргументом
///   `-plastinka.sources.disabled '(archive,jamendo,soundcloud,yandex,youtube,youtubeVideos)'`: с этого Mac в сеть
///   источников не ходим.
enum DemoLibrary {
    private struct Song {
        let title: String
        let artist: String
        let color: UInt32
        let seconds: Int
    }

    private static let songs: [Song] = [
        Song(title: "Северный ветер", artist: "Полярная станция", color: 0x2F6F8F, seconds: 64),
        Song(title: "Midnight Ferry (feat. Lowlight) — Extended Harbour Mix", artist: "Harbor Lights, Lowlight",
             color: 0x7A3E9D, seconds: 88),
        Song(title: "Тихий час", artist: "Комната 404", color: 0xC2502E, seconds: 52),
        Song(title: "Glass Garden", artist: "Mira Vale", color: 0x3E8E5A, seconds: 71),
        Song(title: "Дом на сваях", artist: "Вечерний трамвай, Сойка, Kestrel", color: 0xD9A441, seconds: 95),
        Song(title: "Neon Tide", artist: "Coastline", color: 0x1F4E9C, seconds: 47),
        Song(title: "Утро в Мурманске", artist: "Полярная станция", color: 0x8C2F39, seconds: 60),
        Song(title: "Paper Planes", artist: "Lowlight, Mira Vale", color: 0x5B6770, seconds: 77),
        Song(title: "Зелёный свет", artist: "Сойка", color: 0x2E9C8E, seconds: 41),
        Song(title: "Static Bloom", artist: "Kestrel", color: 0xB3366B, seconds: 99),
    ]

    static let playlistName = "Демо: в дорогу"

    private static var defaults: UserDefaults { .standard }

    /// Пустая библиотека и `-NDemoLibrary YES` — положить демо-треки. Сбой — строка в debug.log, запуск идёт дальше.
    static func seedIfRequested(store: LibraryStore) async {
        guard defaults.bool(forKey: "NDemoLibrary") else { return }
        let paths = store.paths
        do {
            guard try store.allTracks().isEmpty else { return }
            let importer = ImportQueue(store: store, covers: CoverStore(paths: paths))
            let covers = CoverStore(paths: paths)
            let folder = FileManager.default.temporaryDirectory.appending(path: "demo-library", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var ids: [String] = []
            for song in songs {
                let url = folder.appending(path: "\(song.artist) - \(song.title).wav")
                let beat = defaults.bool(forKey: "NDemoBeat")
                try await Task.detached(priority: .userInitiated) {
                    if beat {
                        try Self.writeBeat(to: url, seconds: song.seconds)
                    } else {
                        try Self.writeTone(to: url, seconds: song.seconds)
                    }
                }.value
                guard case .added(let id) = await importer.importFile(url) else {
                    DebugLog.append("demo: import failed \(song.title)", paths: paths)
                    continue
                }
                let png = Self.cover(song.color)
                let record = try await Task.detached { try covers.ingest(png, source: .file) }.value
                Self.simulatorReadable(record, png: png, paths: paths)
                try store.setCover(record, scope: .track(id))
                ids.append(id)
            }
            // «Мне нравится» — новые сверху: первый трек списка — с самой поздней датой.
            let now = Date()
            for (index, id) in ids.enumerated().reversed() {
                try store.place(trackID: id, in: .liked, at: now.addingTimeInterval(Double(-index)))
            }
            let playlist = try store.createPlaylist(name: playlistName)
            for id in ids.prefix(6) {
                try store.place(trackID: id, in: .playlist(playlist))
            }
            if defaults.bool(forKey: "NDemoCollection") {
                try await seedCollection(store: store, ids: ids, importer: importer, covers: covers, folder: folder)
            }
        } catch {
            DebugLog.append("demo: seed failed \(error)", paths: paths)
        }
    }

    /// Открыть экран и включить трек по аргументам запуска — когда «Мне нравится» прочитано.
    @MainActor static func stage(_ app: AppModel) async {
        guard defaults.bool(forKey: "NDemoLibrary") else { return }
        for _ in 0..<50 where app.lists.shelf.liked.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        switch defaults.string(forKey: "NDemoOpen") {
        case "home": app.navigation.tab = .home
        case "liked": app.openMine(.liked)
        case "tracks": app.openMine(.tracks)
        case "playlist":
            if let playlist = app.lists.shelf.playlists.first(where: { $0.name == playlistName }) {
                app.openPlaylist(playlist.id)
            }
        default: break
        }
        if let text = defaults.string(forKey: "NDemoEdit"), let first = app.lists.shelf.liked.compactMap(\.savedTrack).first {
            DemoEdit.shared.query = text
            DemoEdit.shared.track = first
        }
        guard defaults.object(forKey: "NDemoPlay") != nil else { return }
        let liked = app.lists.shelf.liked.compactMap(\.savedTrack)
        let index = defaults.integer(forKey: "NDemoPlay")
        guard liked.indices.contains(index) else { return }
        app.play(liked, startAt: index)
        try? await Task.sleep(for: .seconds(1))
        let seek = defaults.double(forKey: "NDemoSeek")
        if seek > 0 {
            await app.player.seek(to: Double(liked[index].durationMs) / 1000 * seek)
        }
        if defaults.bool(forKey: "NDemoPause") {
            app.player.pause()
        }
        if defaults.bool(forKey: "NDemoNowPlaying") {
            app.navigation.showsNowPlaying = true
        }
    }

    /// Сколько раз «слушали» каждый демо-трек в этом году (по порядку `songs`) и в прошлом (для ▲ ▼).
    private static let demoPlays = [34, 9, 22, 18, 15, 12, 26, 8, 6, 4]
    private static let demoPlaysLastYear = [3, 0, 0, 2, 0, 0, 0, 5, 9, 6]

    /// `-NDemoCollection YES`: прослушивания, второй плейлист, подкаст и «Распознанное» — все разделы «Моё» не пусты.
    private static func seedCollection(store: LibraryStore, ids: [String], importer: ImportQueue, covers: CoverStore,
                                       folder: URL) async throws {
        let now = Date()
        let calendar = Calendar.current
        let yearStart = calendar.dateInterval(of: .year, for: now)?.start ?? now
        for (index, id) in ids.enumerated() where index < songs.count {
            let song = songs[index]
            func play(_ number: Int, at date: Date) throws {
                let playID = "demo-\(index)-\(number)-\(Int(date.timeIntervalSince1970))"
                try store.beginPlay(PlayStart(id: playID, trackID: id, streamID: nil, title: song.title,
                                              artist: song.artist, album: nil, artworkURL: nil,
                                              durationSeconds: Double(song.seconds), startedAt: date,
                                              source: .library, context: .liked,
                                              utcOffset: TimeZone.current.secondsFromGMT(for: date)))
                try store.updatePlay(id: playID, playedSeconds: Double(song.seconds), endReason: .finished)
            }
            for number in 0..<demoPlays[index] {
                // Вечера последних недель; в начале января — не раньше начала года.
                let back = Double(index * 2) + Double(number) * 1.3 + 0.2
                let date = max(now.addingTimeInterval(-back * 86_400 - Double((number % 5) * 3_600)),
                               yearStart.addingTimeInterval(Double(number) * 600))
                try play(number, at: date)
            }
            for number in 0..<demoPlaysLastYear[index] {
                try play(1_000 + number, at: yearStart.addingTimeInterval(-Double(number + 1) * 2 * 86_400))
            }
        }
        let evening = try store.createPlaylist(name: "Демо: вечер", at: now.addingTimeInterval(60))
        for id in ids.suffix(4) {
            try store.place(trackID: id, in: .playlist(evening))
        }
        // Подкаст: длинная «запись» того же тона, отдельно от музыки.
        let url = folder.appending(path: "Радио Окраина - Демо-выпуск 12. Как звучит город.wav")
        try await Task.detached(priority: .userInitiated) { try Self.writeTone(to: url, seconds: 180) }.value
        if case .added(let id) = await importer.importFile(url) {
            let png = Self.cover(0x4A3B8C)
            let record = try await Task.detached { try covers.ingest(png, source: .file) }.value
            Self.simulatorReadable(record, png: png, paths: store.paths)
            try store.setCover(record, scope: .track(id))
            try store.setKind(trackID: id, .podcast)
        }
        _ = try store.addRecognized(NewRecognizedSong(title: "Демо: Лунная дорожка", artist: "Северное сияние"),
                                    at: now.addingTimeInterval(-3_600))
    }

    /// `-NDemoMineScroll <раздел>`: корень «Моё» прокручивается к разделу, когда разделы отрисовались.
    @MainActor static func scrollMine(_ proxy: ScrollViewProxy) async {
        guard let raw = defaults.string(forKey: "NDemoMineScroll"), let anchor = MineAnchor(rawValue: raw) else { return }
        // Разделы итогов появляются, когда посчитан журнал: прокрутка — несколько раз, пока всё не встало.
        for _ in 0..<6 {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            proxy.scrollTo(anchor, anchor: .top)
        }
    }

    /// В Симуляторе программный HEVC виснет, когда обложек декодируется сразу несколько (пул задач встаёт — заодно и
    /// «Итоги»). Демо-обложки однотонные: их файлы .heic перезаписываются тем же PNG — ImageIO узнаёт формат по
    /// содержимому. Только Симулятор и только демо; на телефоне обложки — обычный HEIC.
    private nonisolated static func simulatorReadable(_ record: CoverRecord, png: Data, paths: StoragePaths) {
        #if targetEnvironment(simulator)
        try? png.write(to: paths.coverURL(sha256: record.sha256))
        try? png.write(to: paths.coverThumbURL(sha256: record.sha256))
        #endif
    }

    /// WAV, моно 44,1 кГц: синус 220 Гц на −66 dBFS — в динамиках Мака его не слышно, а упаковка видит звук.
    private nonisolated static func writeTone(to url: URL, seconds: Int) throws {
        let rate = 44_100.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let chunk = AVAudioFrameCount(rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let samples = buffer.floatChannelData?[0] else { return }
        var phase = 0.0
        for _ in 0..<seconds {
            for frame in 0..<Int(chunk) {
                samples[frame] = Float(0.0005 * sin(phase))
                phase += 2 * .pi * 220 / rate
            }
            buffer.frameLength = chunk
            try file.write(from: buffer)
        }
    }

    /// WAV, моно 44,1 кГц: 8-секундный круг — 4 с бочки (свип 120 → 50 Гц, спад 0,15 с, пик −30 dBFS) на каждую долю
    /// 120 BPM и хэтов на восьмых, 4 с хэтов и «голоса» (400/600/900 Гц с вибрато, громче бочки по RMS) без баса.
    private nonisolated static func writeBeat(to url: URL, seconds: Int) throws {
        let rate = 44_100.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        let chunk = AVAudioFrameCount(rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let samples = buffer.floatChannelData?[0] else { return }
        let kickPeak = 0.032, hatPeak = 0.012, voicePeak = 0.03
        for second in 0..<seconds {
            for frame in 0..<Int(chunk) {
                let t = Double(second) + Double(frame) / rate
                let cycle = t.truncatingRemainder(dividingBy: 8)
                let beat = t.truncatingRemainder(dividingBy: 0.5)
                let eighth = t.truncatingRemainder(dividingBy: 0.25)
                var x = 0.0
                if cycle < 4 {
                    let phase = 2 * Double.pi * (50 * beat + 70 * 0.03 * (1 - exp(-beat / 0.03)))
                    x += kickPeak * sin(phase) * exp(-beat / 0.15) * min(1, beat / 0.002)
                } else {
                    let vibrato = 1 + 0.01 * sin(2 * .pi * 5 * t)
                    x += voicePeak * (sin(2 * .pi * 400 * vibrato * t) + 0.6 * sin(2 * .pi * 600 * vibrato * t)
                        + 0.4 * sin(2 * .pi * 900 * vibrato * t)) / 2 * min(1, (cycle - 4) / 0.05)
                }
                if eighth < 0.15 {
                    let hat = (sin(2 * .pi * 6_000 * eighth) + sin(2 * .pi * 8_300 * eighth + 1)
                        + sin(2 * .pi * 10_100 * eighth + 2)) / 3
                    x += hatPeak * hat * exp(-eighth / 0.03) * min(1, eighth / 0.0005)
                }
                samples[frame] = Float(x)
            }
            buffer.frameLength = chunk
            try file.write(from: buffer)
        }
    }

    /// Однотонная обложка 600×600, PNG.
    private nonisolated static func cover(_ rgb: UInt32) -> Data {
        let color = UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                            blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        }
    }
}

/// `-NDemoEdit <текст>`: какой трек открыть в «Информации» и что набрать в поле исполнителя.
@MainActor @Observable
final class DemoEdit {
    static let shared = DemoEdit()
    var track: LibraryTrack?
    @ObservationIgnored var query: String?

    /// Текст для поля — один раз.
    func takeQuery() -> String? {
        defer { query = nil }
        return query
    }
}

/// Лист «Информация» для `-NDemoEdit` (в «Моё»).
struct DemoEditHost: ViewModifier {
    @Bindable private var demo = DemoEdit.shared

    func body(content: Content) -> some View {
        content.sheet(item: $demo.track) { track in
            TrackInfoSheet(track: track)
        }
    }
}
#endif
