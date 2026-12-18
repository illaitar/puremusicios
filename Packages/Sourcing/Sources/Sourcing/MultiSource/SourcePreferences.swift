import Foundation
import Synchronization
import Core

/// Какие источники включены (Настройки → «Источники»). В приложении это ключи SettingsStore
/// `sources.disabled` (rawValue выключенных и `youtubeVideos` — выключенные «Видео YouTube») и `sources.jamendoClientID`.
public struct SourcePreferences: Equatable, Sendable {
    public static let defaultPriority: [Provider] = [.youtube, .yandex, .soundcloud, .archive, .jamendo, .zaycev]
    /// Имя «Видео YouTube» в `sources.disabled`. Это не `Provider`: видео идут тем же YouTube (задача 6б).
    public static let videosRaw = "youtubeVideos"

    public var disabled: Set<Provider>
    /// «Видео YouTube» выключены своим переключателем.
    public var videosDisabled: Bool
    public var jamendoClientID: String
    /// План 29: вход в Яндекс и Плюс. Яндекс участвует в поиске и сохранении только `.ready` (как Jamendo — с ключом):
    /// без входа файла не дадут, без Плюса — только отрывки.
    public var yandex: YandexAccess
    /// nil сохраняет автоматические правила выбора файла и потока.
    public let priorityOrder: [Provider]?

    public init(disabled: Set<Provider> = [], videosDisabled: Bool = false, jamendoClientID: String = "",
                yandex: YandexAccess = .signedOut, priority: [Provider] = []) {
        self.disabled = disabled
        self.videosDisabled = videosDisabled
        self.jamendoClientID = jamendoClientID
        self.yandex = yandex
        let supported = Set(Self.defaultPriority)
        var seen = Set<Provider>()
        let ordered = priority.filter { supported.contains($0) && seen.insert($0).inserted }
        priorityOrder = ordered.isEmpty ? nil : ordered + Self.defaultPriority.filter { !seen.contains($0) }
    }

    /// Из значений настроек; незнакомые имена пропускаются.
    public init(disabledRaw: [String], jamendoClientID: String, yandex: YandexAccess = .signedOut,
                priorityRaw: [String] = []) {
        self.init(disabled: Set(disabledRaw.compactMap(Provider.init(rawValue:))),
                  videosDisabled: disabledRaw.contains(Self.videosRaw), jamendoClientID: jamendoClientID,
                  yandex: yandex, priority: priorityRaw.compactMap(Provider.init(rawValue:)))
    }

    /// Для записи в настройки: по алфавиту, чтобы запись не менялась без причины.
    public var disabledRaw: [String] {
        (disabled.map(\.rawValue) + (videosDisabled ? [Self.videosRaw] : [])).sorted()
    }

    /// Ключ Jamendo без пробелов по краям; пустой — nil.
    public var jamendoKey: String? {
        let key = jamendoClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    public func isEnabled(_ provider: Provider) -> Bool { !disabled.contains(provider) }

    /// Включён и готов к работе: Jamendo — ещё и с ключом, Яндекс — со входом и без известного отсутствия Плюса.
    public func isActive(_ provider: Provider) -> Bool {
        guard isEnabled(provider) else { return false }
        switch provider {
        case .jamendo: return jamendoKey != nil
        case .yandex: return yandex == .ready
        default: return true
        }
    }

    /// Те же настройки с одним переключённым источником.
    public func setting(_ provider: Provider, enabled: Bool) -> SourcePreferences {
        var copy = self
        if enabled { copy.disabled.remove(provider) } else { copy.disabled.insert(provider) }
        return copy
    }

    /// Группа «Видео» под песнями: свой переключатель включён и YouTube Music работает.
    public var showsVideos: Bool { !videosDisabled && isActive(.youtube) }

    /// Те же настройки с переключённым «Видео YouTube».
    public func settingVideos(enabled: Bool) -> SourcePreferences {
        var copy = self
        copy.videosDisabled = !enabled
        return copy
    }
}

/// Доступ к звуку Яндекса (план 29): не вошёл; вошёл, но Плюса нет (известно из аккаунта или по отрывку); готов.
public enum YandexAccess: String, Equatable, Sendable {
    case signedOut, noPlus, ready

    /// Почему Яндекс не участвует; у `.ready` — nil.
    public var refusal: SourceAccessError? {
        switch self {
        case .signedOut: .signInRequired(.yandex)
        case .noPlus: .subscriptionRequired(.yandex)
        case .ready: nil
        }
    }
}

/// Текущие настройки для фоновых поиска и сохранения. Приложение кладёт сюда снимок SettingsStore
/// при запуске и после каждой правки.
public final class SourcePreferencesBox: Sendable {
    private let value: Mutex<SourcePreferences>

    public init(_ initial: SourcePreferences = SourcePreferences()) {
        value = Mutex(initial)
    }

    public var current: SourcePreferences { value.withLock { $0 } }

    public func set(_ preferences: SourcePreferences) {
        value.withLock { $0 = preferences }
    }
}
