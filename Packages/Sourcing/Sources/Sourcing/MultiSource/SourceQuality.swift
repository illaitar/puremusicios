import Core

/// Честное качество файла или потока у источника: по нему тихо выбирается, откуда брать трек.
/// Лестница пользователя (2026-12-06): без потерь > Opus 160 ≈ AAC 256 > MP3 320 > MP3 128.
public struct SourceQuality: Equatable, Hashable, Sendable {
    public var codec: Codec
    /// 0 — источник битрейт не сообщает.
    public var kbps: Int
    public var lossless: Bool
    /// Битрейт ожидаемый, а не известный (YouTube до resolve): в подписи «≈».
    public var approximate: Bool

    public init(codec: Codec, kbps: Int, lossless: Bool = false, approximate: Bool = false) {
        self.codec = codec
        self.kbps = kbps
        self.lossless = lossless
        self.approximate = approximate
    }

    /// Ступень: 5 — без потерь; 4 — Opus ≥ 120 или AAC ≥ 192; 3 — MP3 ≥ 256; 2 — Opus 64–119, AAC 112–191,
    /// MP3 160–255; 1 — MP3 112–159 (Bandcamp 128); 0 — остальное и неизвестный битрейт.
    public var tier: Int {
        if lossless { return 5 }
        switch codec {
        case .opus: return kbps >= 120 ? 4 : kbps >= 64 ? 2 : 0
        case .aac: return kbps >= 192 ? 4 : kbps >= 112 ? 2 : 0
        case .mp3: return kbps >= 256 ? 3 : kbps >= 160 ? 2 : kbps >= 112 ? 1 : 0
        case .flac, .alac, .pcm, .vorbis: return 0
        }
    }

    /// «FLAC», «MP3 320», «Opus ≈ 137»; битрейт неизвестен — только кодек.
    public var label: String {
        let name = switch codec {
        case .opus: "Opus"
        case .aac: "AAC"
        case .mp3: "MP3"
        case .flac: "FLAC"
        case .alac: "ALAC"
        case .pcm: "PCM"
        case .vorbis: "Vorbis"
        }
        if lossless || kbps == 0 { return name }
        return approximate ? "\(name) ≈ \(kbps)" : "\(name) \(kbps)"
    }

    /// YouTube до resolve: itag 251 (Opus ≈ 137) — так почти всегда; точное значение даст resolve.
    public static let youtubeExpected = SourceQuality(codec: .opus, kbps: 137, approximate: true)
    /// Поток YouTube для прослушки: itag 140, AAC ≈ 129.
    public static let youtubeStream = SourceQuality(codec: .aac, kbps: 129, approximate: true)
    /// Bandcamp: mp3-128 (FLAC за email-гейтом — non-goal спеки).
    public static let bandcamp128 = SourceQuality(codec: .mp3, kbps: 128)
    /// Яндекс Музыка с Плюсом до resolve: MP3 320 (точное даст download-info, план 29).
    public static let yandexExpected = SourceQuality(codec: .mp3, kbps: 320, approximate: true)
    /// SoundCloud до resolve: AAC 160 по HLS (`aac_160k`) — сегодня основной полный вариант (план 30).
    public static let soundcloudExpected = SourceQuality(codec: .aac, kbps: 160, approximate: true)
}

extension Provider {
    /// При равной ступени: YouTube (быстрый resolve), Archive, Jamendo, Bandcamp.
    public var tieBreakRank: Int {
        switch self {
        case .youtube: 0
        case .archive: 1
        case .jamendo: 2
        case .bandcamp: 3
        case .fileImport: 4
        case .mashup: 5
        case .yandex: 6
        case .soundcloud: 7
        case .zaycev: 8
        }
    }
}

/// Порядок предложений одного трека: ступень качества по убыванию, при равной — `Provider.tieBreakRank`,
/// дальше — как пришли. Без качества (сохранить или слушать нельзя) — в конец.
/// План 29: при сохранении Яндекс (подтверждённое совпадение — иначе его в строке нет) идёт первым, выше только
/// «без потерь»: MP3 320 с точными метаданными лучше Opus ≈ 137 YouTube. При прослушке Яндекс — последним:
/// движок настроен на YouTube, поток Яндекса — запасной.
/// План 30: порядок сохранения по умолчанию — Яндекс → YouTube → SoundCloud → остальные (Archive, Jamendo, Bandcamp)
/// по качеству; выше всех по-прежнему «без потерь». Полосы: без потерь 4, Яндекс 3, YouTube 2, SoundCloud 1, прочие 0.
/// Для прежних источников порядок тот же (Opus ≈ 137 YouTube и так выше любого их MP3), SoundCloud (AAC 160) встаёт
/// выше MP3 Archive — решение пользователя.
public enum SourceRanking {
    public static func forSaving(_ offers: [SourceOffer], priority: [Provider]? = nil) -> [SourceOffer] {
        sorted(offers, by: \.saveQuality, priority: priority) { offer, quality in
            if quality?.lossless == true { return 4 }
            switch offer.provider {
            case .yandex: return 3
            case .youtube: return 2
            case .soundcloud: return 1
            default: return 0
            }
        }
    }

    public static func forStreaming(_ offers: [SourceOffer], priority: [Provider]? = nil) -> [SourceOffer] {
        sorted(offers, by: \.streamQuality, priority: priority) { offer, _ in offer.provider == .yandex ? 0 : 1 }
    }

    static func sorted(_ offers: [SourceOffer], by quality: (SourceOffer) -> SourceQuality?, priority: [Provider]?,
                       band: (SourceOffer, SourceQuality?) -> Int) -> [SourceOffer] {
        let keys = offers.enumerated().map { index, offer in
            let q = quality(offer)
            let rank = priority.map { order in
                order.count - (order.firstIndex(of: offer.provider) ?? order.count)
            } ?? band(offer, q)
            // Без качества — в самый конец, какой бы ни была полоса.
            return (q == nil ? -1 : rank, q?.tier ?? -1, -offer.provider.tieBreakRank, -index)
        }
        return offers.indices.sorted { keys[$0] > keys[$1] }.map { offers[$0] }
    }
}
