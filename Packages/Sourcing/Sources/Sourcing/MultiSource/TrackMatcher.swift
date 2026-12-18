import Foundation

/// Один ли это трек у разных источников и насколько строка подходит к запросу (план 06).
/// Нормализация названий и артистов — та же, что у альбомов раунда 3 (`AlbumMatching`).
public enum TrackMatcher {
    /// Та же запись у разных источников расходится на 1–2 с; концертная или другая версия — обычно на десятки.
    public static let durationToleranceSeconds = 4

    /// Название и артист совпадают (`AlbumMatching`; артист неизвестен — не совпадает). Длительности, если известны
    /// обе, — не дальше 4 с; иначе альбомы, если известны оба, — те же.
    public static func isSameTrack(_ a: Candidate, _ b: Candidate) -> Bool {
        guard AlbumMatching.normalized(a.title) == AlbumMatching.normalized(b.title),
              AlbumMatching.artistsMatch(a.artist, b.artist) else { return false }
        if let x = a.durationSeconds, let y = b.durationSeconds {
            return abs(x - y) <= durationToleranceSeconds
        }
        if let x = a.album, let y = b.album {
            return AlbumMatching.normalized(x) == AlbumMatching.normalized(y)
        }
        return true
    }

    /// План 30: у SoundCloud — только уверенное совпадение. Длительности обе и не дальше 3 с.
    public static let soundcloudToleranceSeconds = 3

    /// Тот же трек у строки и предложения. Если с любой стороны SoundCloud (перезаливы, ремиксы, миксы, эдиты под тем же
    /// названием), правило строже общего (план 30):
    /// - нормализованные названия равны (скобки, кроме ремастера, — часть названия: «… (Remix)» ≠ «…»);
    /// - исполнитель строки совпадает с исполнителем SoundCloud или с тем, кто залил (`SourceOffer.uploader`);
    /// - длительности известны обе и расходятся не больше чем на 3 с;
    /// - пометка версии (`versionWords`: remix, mix, edit, live, cover, sped up…) есть у одной стороны и нет у другой —
    ///   не тот же трек.
    /// Остальные источники — `isSameTrack(_:_:)` для кандидатов.
    public static func isSameTrack(_ display: Candidate, _ offer: SourceOffer) -> Bool {
        let other = offer.candidate
        if display.provider == .zaycev || other.provider == .zaycev {
            guard versionMarks(display) == versionMarks(other) else { return false }
        }
        guard display.provider == .soundcloud || other.provider == .soundcloud else { return isSameTrack(display, other) }
        guard AlbumMatching.normalized(display.title) == AlbumMatching.normalized(other.title),
              AlbumMatching.artistsMatch(display.artist, other.artist)
                || AlbumMatching.artistsMatch(display.artist, offer.uploader),
              let x = display.durationSeconds, let y = other.durationSeconds,
              abs(x - y) <= soundcloudToleranceSeconds else { return false }
        return versionMarks(display) == versionMarks(other)
    }

    /// Слова, которыми помечают другую версию записи: ремикс, микс, эдит, концерт, кавер, ускоренная и т. п.
    static let versionWords: Set<String> = [
        "remix", "remixed", "mix", "edit", "bootleg", "mashup", "rework", "flip", "vip", "cover", "live", "sped",
        "slowed", "nightcore", "instrumental", "acapella", "acappella", "karaoke", "reprise", "dub", "ремикс", "кавер",
        "лайв", "мэшап",
    ]

    /// Пометки версии в названии и исполнителе.
    static func versionMarks(_ candidate: Candidate) -> Set<String> {
        Set(words([candidate.title, candidate.artist ?? ""].joined(separator: " ")).filter(versionWords.contains))
    }

    /// Слова для поиска и сравнения: нижний регистр, ё → е, только буквы и цифры.
    public static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// Доля слов запроса, с которых начинается какое-нибудь слово названия, артиста или альбома: 0…1.
    public static func relevance(query: String, _ candidate: Candidate) -> Double {
        let wanted = words(query)
        guard !wanted.isEmpty else { return 0 }
        let haystack = words([candidate.title, candidate.artist ?? "", candidate.album ?? ""].joined(separator: " "))
        let hits = wanted.filter { word in haystack.contains { $0.hasPrefix(word) } }.count
        return Double(hits) / Double(wanted.count)
    }

    /// Слова запроса, которые трек не называют: служебные и пометки записи или формата («the», «live», «flac»).
    /// Строке «только у другого источника» иметь их не обязательно (`SourceMerge`).
    static let fillerWords: Set<String> = [
        "a", "an", "the", "and", "of", "in", "on", "at", "by", "to", "for", "with", "from", "vs", "feat", "ft",
        "featuring", "и", "в", "во", "на", "с", "со", "по", "из", "у", "от", "для", "к",
        "live", "concert", "official", "video", "audio", "lyrics", "lyric", "hd", "hq", "flac", "mp3", "lossless", "full",
        "album", "remaster", "remastered", "version", "концерт", "лайв", "живой", "альбом", "клип",
    ]

    /// Значимые слова запроса: та же нормализация, что у `words`, без `fillerWords`.
    public static func significantWords(_ query: String) -> [String] {
        words(query).filter { !fillerWords.contains($0) }
    }

    /// Каждое значимое слово запроса начинает какое-нибудь слово собственных названия, артиста или альбома строки
    /// (как в `relevance`). Название и описание элемента, где строку нашли, сюда не входят: их у кандидата нет.
    public static func coversQuery(_ query: String, _ candidate: Candidate) -> Bool {
        let haystack = words([candidate.title, candidate.artist ?? "", candidate.album ?? ""].joined(separator: " "))
        return significantWords(query).allSatisfy { word in haystack.contains { $0.hasPrefix(word) } }
    }

    /// «Тот же трек у другого источника»: «артист название».
    public static func lookupQuery(_ candidate: Candidate) -> String {
        [candidate.artist, candidate.title].compactMap { $0 }.joined(separator: " ")
    }
}
