import Foundation
import Core
import Library
import Sourcing

/// Ссылки для «Поделиться» (план 28): публичная страница источника трека, альбом и канал YouTube Music.
/// Только адреса — по сети ничего не ходит.
public enum ShareLinks {
    /// Страница трека у источника: YouTube Music (`watch?v=`), Internet Archive, Jamendo, Яндекс Музыка, SoundCloud
    /// (план 30: путь страницы из паспорта), Bandcamp (если в паспорте ссылка). Импорт из файла и миксапы — nil: публичного источника нет.
    public static func track(provider: Provider, providerID: String) -> URL? {
        // Тот же адрес, что пишет резервная копия (план 23): один источник правды.
        LibraryStore.sourceURL(provider: provider.rawValue, providerID: providerID).flatMap(URL.init(string:))
    }

    /// Почему ссылки нет — подпись в листе; ссылка есть — nil.
    public static func missingReason(provider: Provider, providerID: String) -> String? {
        guard track(provider: provider, providerID: providerID) == nil else { return nil }
        switch provider {
        case .fileImport:
            return "Трек добавлен из файла — публичной ссылки у него нет."
        case .mashup:
            // Версия трека («Сделать версию…», план 24): `<id трека>~<стиль>#n`; миксап — `<id проекта>#n`.
            return providerID.contains("~")
                ? "Это версия трека, сделанная в Н.Музыке, — публичной ссылки у неё нет."
                : "Это миксап, собранный в Н.Музыке, — публичной ссылки у него нет."
        case .bandcamp:
            return "У этого трека с Bandcamp не сохранилась ссылка на страницу."
        case .youtube, .archive, .jamendo, .yandex, .soundcloud, .zaycev:
            return "У этого трека не сохранилась ссылка на источник."
        }
    }

    /// Альбом YouTube Music (`MPREb_…`).
    public static func album(browseID: String?) -> URL? {
        guard let browseID, !browseID.isEmpty else { return nil }
        return URL(string: "https://music.youtube.com/browse/\(browseID)")
    }

    /// Канал исполнителя на YouTube Music (`UC…`).
    public static func artist(browseID: String?) -> URL? {
        guard let browseID, !browseID.isEmpty else { return nil }
        return URL(string: "https://music.youtube.com/channel/\(browseID)")
    }
}

/// Текст для «Поделиться»: «Артист — Название», ссылки — отдельной строкой (мессенджеры делают из неё превью).
public enum ShareText {
    /// «Radiohead — Airbag»; исполнителя нет — только название.
    public static func line(artist: String?, title: String) -> String {
        let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return artist.isEmpty ? title : "\(artist) — \(title)"
    }

    /// Трек: строка и ссылка под ней (если есть).
    public static func track(artist: String?, title: String, link: URL?) -> String {
        [line(artist: artist, title: title), link?.absoluteString].compactMap { $0 }.joined(separator: "\n")
    }

    /// Список: заголовок и его ссылка, пустая строка, подпись («Популярное:»), «1. Артист — Название» и ссылка
    /// под строкой, где она есть. Строк нет — только заголовок.
    public static func list(header: String, link: URL?, caption: String?, lines: [ShareLine]) -> String {
        var out = [header]
        if let link { out.append(link.absoluteString) }
        guard !lines.isEmpty else { return out.joined(separator: "\n") }
        out.append("")
        if let caption { out.append(caption) }
        for (index, entry) in lines.enumerated() {
            out.append("\(index + 1). \(line(artist: entry.artist, title: entry.title))")
            if let link = entry.link { out.append(link.absoluteString) }
        }
        return out.joined(separator: "\n")
    }
}

/// Строка списка «Поделиться»: «Артист — Название» и ссылка на источник, если она есть.
public struct ShareLine: Equatable, Sendable {
    public var artist: String?
    public var title: String
    public var link: URL?

    public init(artist: String?, title: String, link: URL?) {
        self.artist = artist
        self.title = title
        self.link = link
    }
}

/// Трек в листе «Поделиться»: что показать на карточке, какая у него ссылка (или почему её нет) и есть ли файл.
public struct ShareTrack: Equatable, Sendable {
    public var title: String
    public var artist: String?
    public var album: String?
    public var link: URL?
    /// Подпись вместо пункта «Ссылка»; ссылка есть — nil.
    public var missingLinkReason: String?
    /// Файл на iPhone: только у сохранённого трека (поток — без файла).
    public var hasFile: Bool

    public init(title: String, artist: String?, album: String?, link: URL?, missingLinkReason: String?, hasFile: Bool) {
        self.title = title
        self.artist = artist
        self.album = album
        self.link = link
        self.missingLinkReason = missingLinkReason
        self.hasFile = hasFile
    }

    public static func library(_ track: LibraryTrack) -> ShareTrack {
        ShareTrack(title: track.title, artist: track.artistName, album: track.albumTitle,
                   link: ShareLinks.track(provider: track.provider, providerID: track.providerID),
                   missingLinkReason: ShareLinks.missingReason(provider: track.provider, providerID: track.providerID),
                   hasFile: true)
    }

    public static func stream(_ candidate: Candidate) -> ShareTrack {
        ShareTrack(title: candidate.title, artist: candidate.artist, album: candidate.album,
                   link: ShareLinks.track(provider: candidate.provider, providerID: candidate.providerID),
                   missingLinkReason: ShareLinks.missingReason(provider: candidate.provider,
                                                               providerID: candidate.providerID),
                   hasFile: false)
    }

    /// Текст к карточке: «Артист — Название» и ссылка.
    public var text: String { ShareText.track(artist: artist, title: title, link: link) }

    /// Имя файла без расширения: «Артист — Название».
    public var fileName: String { ShareText.line(artist: artist, title: title) }
}

/// Альбом, плейлист или исполнитель в листе «Поделиться»: список текстом и что ляжет на карточку-коллаж.
public struct ShareCollection: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case album, playlist, artist
    }

    public var kind: Kind
    public var title: String
    /// Исполнитель альбома (на карточке — под названием); у плейлиста и исполнителя — nil.
    public var artist: String?
    /// «Альбом · 1997 · 12 треков · 53 мин», «Плейлист · 8 треков», «12 млн слушателей в месяц».
    public var subtitle: String
    /// Альбом YouTube Music, канал исполнителя; у плейлиста публичной ссылки нет.
    public var link: URL?
    /// Подпись перед списком («Популярное:»).
    public var caption: String?
    public var lines: [ShareLine]
    /// Обложки коллажа карточки: до четырёх.
    public var covers: [ListCover]

    public init(kind: Kind, title: String, artist: String?, subtitle: String, link: URL?, caption: String?,
                lines: [ShareLine], covers: [ListCover]) {
        self.kind = kind
        self.title = title
        self.artist = artist
        self.subtitle = subtitle
        self.link = link
        self.caption = caption
        self.lines = lines
        self.covers = Array(covers.prefix(4))
    }

    /// Первая строка текста: «Radiohead — OK Computer», «Плейлист «В дорогу»», «Radiohead».
    public var header: String {
        switch kind {
        case .album: ShareText.line(artist: artist, title: title)
        case .playlist: "Плейлист «\(title)»"
        case .artist: title
        }
    }

    public var text: String { ShareText.list(header: header, link: link, caption: caption, lines: lines) }

    /// Имя файла карточки без расширения.
    public var fileName: String { header }

    /// Альбом со страницы YouTube Music: треклист, ссылки на найденные треки (серые — без ссылки).
    public static func album(_ details: AlbumDetails) -> ShareCollection {
        let artist = details.artist ?? details.ref.artist
        let lines = details.tracks.map { track in
            ShareLine(artist: track.artist ?? artist, title: track.title,
                      link: track.candidate.flatMap { ShareLinks.track(provider: $0.provider, providerID: $0.providerID) })
        }
        let cover = details.coverURL ?? details.ref.thumbnailURL
        return ShareCollection(kind: .album, title: details.ref.title, artist: artist,
                               subtitle: Formatting.albumSubtitle(details),
                               link: ShareLinks.album(browseID: details.ref.browseID), caption: nil, lines: lines,
                               covers: cover.map { [.remote($0)] } ?? [])
    }

    /// Альбом из «Моё» без сети: скачанные треки, ссылки — по паспортам.
    public static func album(_ album: LibraryAlbum, tracks: [LibraryTrack]) -> ShareCollection {
        ShareCollection(kind: .album, title: album.title, artist: album.artistName,
                        subtitle: "Альбом · " + MineModel.summary(album),
                        link: ShareLinks.album(browseID: album.browseID), caption: nil, lines: tracks.map(line),
                        covers: album.coverSHA256.map { [.library(sha256: $0)] } ?? [])
    }

    /// Плейлист: скачанные и ожидающие строки по порядку; коллаж — как в шапке списка.
    public static func playlist(name: String, items: [ListedTrack]) -> ShareCollection {
        let lines = items.map { item in
            switch item.content {
            case .saved(let track):
                line(track)
            case .pending(let pending):
                ShareLine(artist: pending.artistName, title: pending.title,
                          link: ShareLinks.track(provider: pending.provider, providerID: pending.providerID))
            }
        }
        return ShareCollection(kind: .playlist, title: name, artist: nil,
                               subtitle: "Плейлист · " + Formatting.trackCount(items.count), link: nil, caption: nil,
                               lines: lines, covers: Collage.covers(items))
    }

    /// Исполнитель: канал YouTube Music и «Популярное»; коллаж — обложки релизов (`ArtistModel.collage`).
    public static func artist(_ page: ArtistPage, collage: [URL]) -> ShareCollection {
        let lines = page.topTracks.map { candidate in
            ShareLine(artist: candidate.artist, title: candidate.title,
                      link: ShareLinks.track(provider: candidate.provider, providerID: candidate.providerID))
        }
        return ShareCollection(kind: .artist, title: page.name, artist: nil, subtitle: page.audience ?? "Исполнитель",
                               link: ShareLinks.artist(browseID: page.browseID),
                               caption: lines.isEmpty ? nil : "Популярное:", lines: lines,
                               covers: collage.map { .remote($0) })
    }

    static func line(_ track: LibraryTrack) -> ShareLine {
        ShareLine(artist: track.artistName, title: track.title,
                  link: ShareLinks.track(provider: track.provider, providerID: track.providerID))
    }
}
