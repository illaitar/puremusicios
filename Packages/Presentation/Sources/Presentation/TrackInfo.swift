import Foundation
import Core
import Library

/// Строка листа «Информация».
public struct TrackInfoRow: Equatable, Identifiable, Sendable {
    public let title: String
    public let value: String
    public var id: String { title }
}

/// «Информация» трека: всё из библиотеки, без сети.
public enum TrackInfo {
    public static func rows(_ d: TrackDetails, timeZone: TimeZone = .current) -> [TrackInfoRow] {
        var rows: [(String, String?)] = [
            ("Название", d.title),
            ("Исполнитель", d.artistName ?? "Неизвестный исполнитель"),
            ("Альбом", d.albumTitle.map { title in [title, d.albumYear.map(String.init)].compactMap { $0 }
                .joined(separator: " · ") }),
            ("Длительность", Formatting.duration(d.durationMs / 1_000)),
            ("Источник", "\(providerName(d.provider)) · \(d.providerID)"),
            ("Исходник", "\(Formatting.codecName(d.source.codec)) \(d.source.kbps) кбит/с · "
                + "\(containerName(d.source.container)) · \(d.source.sampleRate / 1_000) кГц"),
            ("Файл", "\(Formatting.codecName(d.codec)) \(d.kbps) кбит/с · \(modeName(d.mode))"),
            ("Размер", Formatting.storage(bytes: d.sizeBytes)),
        ]
        if let lufs = d.loudnessLUFS {
            rows.append(("Громкость", "\(signed(lufs)) LUFS" + (d.peakDB.map { " · пик \(signed($0)) дБ" } ?? "")))
        } else {
            rows.append(("Громкость", "не измерена"))
        }
        rows.append(("Выравнивание", d.gainDB == 0 ? "0 дБ" : "\(signed(d.gainDB)) дБ"))
        rows.append(("Добавлен", date(d.createdAt, timeZone: timeZone) ?? d.createdAt))
        return rows.compactMap { title, value in value.map { TrackInfoRow(title: title, value: $0) } }
    }

    static func providerName(_ provider: Provider) -> String {
        switch provider {
        case .youtube: "YouTube Music"
        case .bandcamp: "Bandcamp"
        case .archive: "Internet Archive"
        case .jamendo: "Jamendo"
        case .yandex: "Яндекс Музыка"
        case .soundcloud: "SoundCloud"
        case .zaycev: "Zaycev.net"
        case .fileImport: "Импорт файла"
        case .mashup: "Миксап"
        }
    }

    static func containerName(_ container: AudioContainer) -> String {
        switch container {
        case .webm: "WebM"
        case .ogg: "Ogg"
        case .mp4: "MP4"
        case .mp3: "MP3"
        case .flac: "FLAC"
        case .caf: "CAF"
        case .wav: "WAV"
        }
    }

    static func modeName(_ mode: PackMode) -> String {
        switch mode {
        case .remux: "без перекодирования"
        case .passthrough: "как есть"
        case .encode: "перекодирован"
        }
    }

    /// −8,9 (настоящий минус, запятая).
    static func signed(_ value: Double) -> String {
        let text = String(format: "%.1f", abs(value)).replacingOccurrences(of: ".", with: ",")
        return value < 0 ? "−" + text : text
    }

    /// "2026-12-05T18:02:11Z" → «5 декабря 2026, 21:02» (в поясе телефона).
    static func date(_ iso: String, timeZone: TimeZone) -> String? {
        guard let date = try? Date(iso, strategy: .iso8601) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.day, .month, .year, .hour, .minute], from: date)
        let months = ["января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября",
                      "октября", "ноября", "декабря"]
        guard let day = c.day, let month = c.month, let year = c.year, let hour = c.hour, let minute = c.minute else {
            return nil
        }
        return String(format: "%d %@ %d, %d:%02d", day, months[month - 1], year, hour, minute)
    }
}
