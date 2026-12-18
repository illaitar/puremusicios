import Foundation
import Core
import Sourcing

extension DownloadFailure {
    /// Отказ нового источника → fail_reason.
    public init(access error: SourceAccessError) {
        switch error {
        case .downloadNotAllowed: self = .downloadNotAllowed
        case .disabled, .allDisabled, .notConfigured: self = .sourcesDisabled
        case .unreachable: self = .network
        case .noUsableAudio: self = .unsupportedCodec
        case .rejected, .blocked, .gone, .badResponse, .notStreamable: self = .sourceUnavailable
        case .signInRequired: self = .signInRequired
        case .subscriptionRequired: self = .subscriptionRequired
        case .regionBlocked: self = .regionBlocked
        }
    }

    /// Ошибка resolve или загрузки у источника. У YouTube — как в плане 02 (403 — «защита изменилась»); у остальных
    /// HTTP 401/403/404/410 — «источник не отдал файл».
    public init(_ error: Error, provider: Provider) {
        if provider != .youtube, case FetchError.http(let status) = error, [401, 403, 404, 410].contains(status) {
            self = .sourceUnavailable
        } else {
            self = DownloadFailure(error)
        }
    }

    /// Причина по-русски с именем источника. Тексты YouTube — как в плане 02; файл — «не читается».
    public func messageRU(provider: Provider) -> String {
        if provider == .fileImport, self == .network || self == .corruptSource {
            return "Файл не читается — он повреждён или недоступен"
        }
        switch self {
        case .sourcesDisabled: return "\(provider.displayName) выключен — включи его в Настройках"
        case .network where provider != .youtube: return "\(provider.displayName) не отвечает — проверь сеть"
        // План 29: Яндекс — своими словами; битый или короткий файл у него — это почти всегда не весь трек.
        case .sourceUnavailable where provider == .yandex: return "Яндекс не отдал трек — попробуй позже"
        case .corruptSource where provider == .yandex: return "Яндекс отдал не весь трек — длительность не совпала с каталогом"
        // План 30: SoundCloud — отрывок Go+, не весь трек, закрыт для страны.
        case .subscriptionRequired where provider == .soundcloud: return SourceAccessError.soundcloudPreviewRU
        case .sourceUnavailable where provider == .soundcloud: return "SoundCloud не отдал трек — попробуй позже"
        case .corruptSource where provider == .soundcloud: return "SoundCloud отдал не весь трек — длительность не совпала"
        case .unsupportedCodec where provider == .soundcloud: return "SoundCloud: нет звука в поддерживаемом формате"
        case .downloadNotAllowed where provider == .zaycev:
            return SourceAccessError.downloadNotAllowed(.zaycev).messageRU
        case .regionBlocked: return "\(provider.displayName) закрыл этот трек для твоей страны"
        case .sourceUnavailable: return "\(provider.displayName) не отдал файл — попробуй позже"
        default: return messageRU
        }
    }
}

extension CoverSource {
    /// Откуда миниатюра строки — по хосту ссылки.
    public static func forThumbnail(_ url: URL) -> CoverSource {
        let host = url.host()?.lowercased() ?? ""
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("ytimg.com") || on("googleusercontent.com") || on("ggpht.com") { return .youtubeFrame }
        if on("archive.org") { return .archive }
        if on("bcbits.com") { return .bandcamp }
        if on("jamendo.com") { return .jamendo }
        if on("yandex.net") || on("yandex.ru") { return .yandex }
        if on("sndcdn.com") { return .soundcloud }
        return .web
    }

    /// Ссылки обложки при сохранении — по очереди, первая пришедшая. У SoundCloud (план 30) миниатюра строки —
    /// `…-t500x500.ext`; сначала оригинал (самый большой, `CoverStore` ужмёт до 1200 px), затем сама миниатюра.
    /// У остальных — сама ссылка.
    public static func coverURLs(for thumbnail: URL) -> [URL] {
        guard forThumbnail(thumbnail) == .soundcloud else { return [thumbnail] }
        let original = SoundCloudTrack.sized(thumbnail, "original")
        return original == thumbnail ? [thumbnail] : [original, thumbnail]
    }
}

extension SourceAccessError {
    /// Чей отказ; у `allDisabled` — ничей.
    var provider: Provider? {
        switch self {
        case .notConfigured(let p), .blocked(let p), .gone(let p), .noUsableAudio(let p), .notStreamable(let p),
             .downloadNotAllowed(let p), .unreachable(let p), .disabled(let p):
            p
        case .rejected(let p, _), .badResponse(let p, _), .signInRequired(let p), .subscriptionRequired(let p),
             .regionBlocked(let p):
            p
        case .allDisabled:
            nil
        }
    }
}
