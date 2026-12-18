import Foundation
import Core

/// Отказ нового источника (Archive, Jamendo, Bandcamp) — с причиной по-русски.
public enum SourceAccessError: Error, Equatable, Sendable, LocalizedError {
    /// Источнику нужен ключ, а его нет (Jamendo без client_id).
    case notConfigured(Provider)
    /// Источник отказал: неверный ключ, 401/403/429.
    case rejected(Provider, String)
    /// Защита от ботов (Bandcamp «Client Challenge»): обходить её мы не будем.
    case blocked(Provider)
    /// Нет такого трека или файла (404/410, пустой ответ metadata).
    case gone(Provider)
    /// У элемента нет звука, который мы умеем взять.
    case noUsableAudio(Provider)
    /// Источник не даёт поток для прослушки.
    case notStreamable(Provider)
    /// Автор запретил скачивание (Jamendo `audiodownload_allowed: false`).
    case downloadNotAllowed(Provider)
    /// Ответ не разобрать или неожиданный статус.
    case badResponse(Provider, String)
    /// Сетевой сбой источника (не YouTube: у YouTube свои тексты плана 02).
    case unreachable(Provider)
    /// Источник выключен в Настройках, а строка — только его (подсказка YouTube при выключенном YouTube).
    case disabled(Provider)
    /// Ни одного включённого источника.
    case allDisabled
    /// План 29: источнику нужен вход (Яндекс без токена или с отозванным).
    case signInRequired(Provider)
    /// План 29: без подписки источник отдаёт только отрывок (Яндекс без Плюса) — отрывок не сохраняем.
    /// План 30: SoundCloud `policy: SNIP` — целиком только по подписке Go+.
    case subscriptionRequired(Provider)
    /// План 30: правообладатель закрыл трек для страны (SoundCloud `policy: BLOCK`).
    case regionBlocked(Provider)

    public var messageRU: String {
        switch self {
        case .notConfigured(let p): "\(p.displayName): нужен ключ — добавь его в Настройках"
        case .rejected(let p, let why): "\(p.displayName) отказал: \(why)"
        case .blocked(let p): "\(p.displayName) закрыт проверкой на робота — открой трек в браузере"
        case .gone(let p): "\(p.displayName): трека больше нет"
        case .noUsableAudio(let p): "\(p.displayName): нет звука в поддерживаемом формате"
        case .notStreamable(.zaycev): "Zaycev.net: гостевой поток недоступен"
        case .notStreamable(let p): "\(p.displayName): слушать можно только после сохранения"
        case .downloadNotAllowed(.zaycev): "Zaycev.net: этот трек недоступен для гостевого скачивания"
        case .downloadNotAllowed(let p): "\(p.displayName): автор запретил скачивание — можно только слушать"
        case .badResponse(let p, let why): "\(p.displayName) ответил непонятно: \(why)"
        case .unreachable(let p): "\(p.displayName) не отвечает — проверь сеть"
        case .disabled(let p): "\(p.displayName) выключен — включи его в Настройках"
        case .allDisabled: "Все источники выключены — включи хотя бы один в Настройках"
        case .signInRequired(let p): p == .yandex ? "Войди в Яндекс в Настройках" : "\(p.displayName): войди в Настройках"
        case .subscriptionRequired(let p):
            switch p {
            case .yandex: "Нужна подписка Плюс — без неё Яндекс отдаёт только 30-секундный отрывок"
            case .soundcloud: Self.soundcloudPreviewRU
            default: "\(p.displayName): нужна подписка — без неё только отрывок"
            }
        case .regionBlocked(let p): "\(p.displayName) закрыл этот трек для твоей страны"
        }
    }

    public var errorDescription: String? { messageRU }

    /// План 30: SNIP SoundCloud — честно, почему не сохраняем.
    public static let soundcloudPreviewRU =
        "SoundCloud отдаёт только 30-секундный отрывок (целиком — по подписке Go+) — отрывок не сохраняю"

    /// Сетевой сбой не-YouTube-источника — с его именем; у YouTube и при «нет сети»/отмене — как есть
    /// (тексты плана 02: «Нет сети», «YouTube не отвечает — проверь сеть или VPN»).
    public static func surface(_ error: Error, provider: Provider) -> Error {
        guard provider != .youtube, let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .cancelled, .notConnectedToInternet, .dataNotAllowed: return error
        default: return SourceAccessError.unreachable(provider)
        }
    }
}

extension Provider {
    /// Имя источника для пользователя.
    public var displayName: String {
        switch self {
        case .youtube: "YouTube Music"
        case .archive: "Internet Archive"
        case .jamendo: "Jamendo"
        case .yandex: "Яндекс Музыка"
        case .soundcloud: "SoundCloud"
        case .zaycev: "Zaycev.net"
        case .bandcamp: "Bandcamp"
        case .fileImport: "Файл"
        case .mashup: "Миксап"
        }
    }
}
