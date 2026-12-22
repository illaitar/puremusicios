import Foundation

public enum Provider: String, Codable, Sendable, CaseIterable {
    case youtube, bandcamp, archive, jamendo
    case fileImport = "import"
    /// Миксап, отрендеренный в «Миксапах»: providerID = `<id проекта>#<номер рендера>`. Перекачать неоткуда.
    case mashup
    /// План 29: Яндекс Музыка по токену импорта (MP3 320 → наш Opus/CAF); providerID — id трека в каталоге.
    case yandex
    /// План 30: SoundCloud (веб-API v2, AAC 160 по HLS → наш Opus/CAF); providerID — «<id>/<путь страницы>».
    case soundcloud
    /// Гостевой поток Zaycev.net. providerID — числовой id записи в каталоге.
    case zaycev
}

/// Кодек. rawValue лежит в базе. Не AudioCodec: так называется typedef в AudioToolbox.
public enum Codec: String, Codable, Sendable {
    case opus, aac, mp3, flac, alac, pcm, vorbis
}

public enum AudioContainer: String, Codable, Sendable {
    case webm, ogg, mp4, mp3, flac, caf, wav
}

/// Что именно лежит в сыром файле от источника.
public struct SourceInfo: Equatable, Codable, Sendable {
    public var codec: Codec
    public var container: AudioContainer
    public var kbps: Int
    public var lossless: Bool
    public var sampleRate: Int

    public init(codec: Codec, container: AudioContainer, kbps: Int, lossless: Bool, sampleRate: Int) {
        self.codec = codec
        self.container = container
        self.kbps = kbps
        self.lossless = lossless
        self.sampleRate = sampleRate
    }
}

/// Откуда трек и как его перекачать (§4.4, таблица passport).
public struct Passport: Equatable, Codable, Sendable {
    public var provider: Provider
    public var providerID: String
    public var source: SourceInfo
    public var fetchedAt: Date

    public init(provider: Provider, providerID: String, source: SourceInfo, fetchedAt: Date) {
        self.provider = provider
        self.providerID = providerID
        self.source = source
        self.fetchedAt = fetchedAt
    }
}
