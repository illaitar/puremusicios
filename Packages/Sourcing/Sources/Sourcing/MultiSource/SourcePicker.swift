import Core

/// Откуда сохранять строку единого списка (решение пользователя 2026-12-06: тихо, из лучшего включённого источника).
/// 1. Предложения строки — из последнего поиска (`OfferBook`); строка не из поиска (подсказка, альбом, ссылка) —
///    только она сама с ожидаемым качеством (`assumed`).
/// 2. Годного без потерь нет, а строка не из поиска или сохранить из её источников нельзя, — короткий
///    (`lookupDeadline`) поиск того же трека у остальных включённых источников. Найденное берётся, только если
///    совпадение подтверждено (`isConfirmed`).
/// 3. Годные — включённые и с `saveQuality`; порядок — `SourceRanking.forSaving`; метаданные — как в строке.
/// 4. План 29: строка Яндекса не из поиска (импорт, точный id) заранее у других не ищется — только после сбоя
///    (`fallbacks`, его зовёт `SaveRouter`, когда все попытки упали).
public struct SourcePicker: Sendable {
    /// Сохранение строки не из поиска ждёт не дольше (решение пользователя: короткий поиск, иначе YouTube).
    public static let defaultLookupDeadline: Double = 4

    let sources: [any OfferSource]
    let preferences: SourcePreferencesBox
    let book: OfferBook
    let lookupDeadline: Double

    public init(sources: [any OfferSource], preferences: SourcePreferencesBox, book: OfferBook,
                lookupDeadline: Double = SourcePicker.defaultLookupDeadline) {
        self.sources = sources
        self.preferences = preferences
        self.book = book
        self.lookupDeadline = lookupDeadline
    }

    /// Предложения в порядке попыток; пустым не бывает: нечего пробовать — честная причина (`SourceAccessError`).
    public func attempts(for display: Candidate, preferences snapshot: SourcePreferences? = nil) async throws -> [SourceOffer] {
        let prefs = snapshot ?? preferences.current
        let known = book.offers(for: display.id)
        let offers = known ?? [Self.initialSaveAttempt(display)]
        var usable = offers.filter { prefs.isActive($0.provider) && $0.saveQuality != nil }
        if var manual = manualAttempts(for: display, preferences: prefs) {
            usable = await manual.prepareKnown()
        } else if !usable.contains(where: { $0.saveQuality?.lossless == true }),
                  !(known == nil && display.provider == .yandex && !usable.isEmpty),
                  known == nil || usable.isEmpty {
            usable += await lookup(display, skipping: Set(offers.map(\.provider)), prefs: prefs)
        }
        try Task.checkCancellation()
        guard !usable.isEmpty else { throw Self.reason(display, offers: offers, prefs: prefs) }
        return SourceRanking.forSaving(usable, priority: prefs.priorityOrder).map { Self.saving($0, as: display) }
    }

    public func manualAttempts(for display: Candidate, preferences prefs: SourcePreferences,
                               including additional: [SourceOffer] = [], only: Set<Provider>? = nil) -> SourceAttempts? {
        guard let order = prefs.priorityOrder else { return nil }
        var offers = additional
        let supplied = Set(additional.map(\.provider))
        offers += (book.offers(for: display.id) ?? [Self.initialSaveAttempt(display)]).filter {
            !supplied.contains($0.provider)
        }
        return SourceAttempts(display: display, offers: offers, sources: sources, preferences: prefs, order: order,
                              use: .file, only: only, deadline: lookupDeadline)
    }

    public func unavailableReason(for display: Candidate, preferences prefs: SourcePreferences) -> SourceAccessError {
        Self.reason(display, offers: book.offers(for: display.id) ?? [Self.assumed(display)], prefs: prefs)
    }

    /// Повторный поиск подтверждённой версии у площадок, которых ещё не пробовали.
    public func fallbacks(for display: Candidate, skipping tried: Set<Provider>,
                          preferences snapshot: SourcePreferences? = nil) async -> [SourceOffer] {
        let prefs = snapshot ?? preferences.current
        let found = await lookup(display, skipping: tried, prefs: prefs)
        return SourceRanking.forSaving(found, priority: prefs.priorityOrder).map { Self.saving($0, as: display) }
    }

    public var currentPreferences: SourcePreferences { preferences.current }

    /// Яндекс сейчас участвует (вход есть, Плюс не известен как отсутствующий).
    public var yandexReady: Bool { preferences.current.isActive(.yandex) }

    /// Откуда сохранится строка, если ничего не искать (подпись «Файл: …»); nil — сохранить неоткуда.
    public func knownBest(for display: Candidate) -> SourceOffer? {
        let prefs = preferences.current
        let offers = book.offers(for: display.id) ?? [Self.assumed(display)]
        let usable = offers.filter { prefs.isActive($0.provider) && $0.saveQuality != nil }
        return SourceRanking.forSaving(usable, priority: prefs.priorityOrder).first
    }

    /// Тот же трек у включённых источников, которых у строки ещё нет. Не успел или упал — просто без него:
    /// сохранение пойдёт из того, что есть.
    func lookup(_ display: Candidate, skipping: Set<Provider>, prefs: SourcePreferences) async -> [SourceOffer] {
        await SourceLookup.find(display, among: sources, preferences: prefs, skipping: skipping,
                                deadline: lookupDeadline) { $0.saveQuality }
    }

    /// Тот же трек, и это подтверждено длительностями (известны обе) или альбомами (известны оба). У строки без
    /// длительности и альбома (подсказка) одного названия мало: концертная запись сохранилась бы вместо студийной.
    public static func isConfirmed(_ display: Candidate, _ found: Candidate) -> Bool {
        isConfirmed(display, SourceOffer(candidate: found, saveQuality: nil, streamQuality: nil))
    }

    /// То же для предложения: у SoundCloud (с любой стороны) — строгое правило плана 30 (`TrackMatcher.isSameTrack(_:_:)`
    /// для предложения: длительности обе и ±3 с, загрузчик может быть исполнителем, пометки версии не смешиваются).
    public static func isConfirmed(_ display: Candidate, _ offer: SourceOffer) -> Bool {
        let found = offer.candidate
        guard TrackMatcher.isSameTrack(display, offer) else { return false }
        return (display.durationSeconds != nil && found.durationSeconds != nil) || (display.album != nil && found.album != nil)
    }

    /// Строка не из поиска: только её источник с ожидаемым качеством.
    public static func assumed(_ candidate: Candidate) -> SourceOffer {
        switch candidate.provider {
        case .youtube:
            YouTubeOffers.offer(candidate)
        case .bandcamp:
            SourceOffer(candidate: candidate, saveQuality: .bandcamp128, streamQuality: .bandcamp128)
        case .archive, .jamendo:
            SourceOffer(candidate: candidate, saveQuality: SourceQuality(codec: .mp3, kbps: 0),
                        streamQuality: SourceQuality(codec: .mp3, kbps: 0))
        case .yandex:
            SourceOffer(candidate: candidate, saveQuality: .yandexExpected, streamQuality: .yandexExpected)
        case .soundcloud:
            SourceOffer(candidate: candidate, saveQuality: .soundcloudExpected, streamQuality: .soundcloudExpected)
        case .zaycev:
            SourceOffer(candidate: candidate, saveQuality: nil, streamQuality: SourceQuality(codec: .mp3, kbps: 0))
        case .fileImport, .mashup:
            SourceOffer(candidate: candidate, saveQuality: nil, streamQuality: nil)
        }
    }

    /// Без записи в книге очередь может проверить точный ID при получении ссылки.
    /// Эта попытка не участвует в подписи «Файл» и не заменяет известное ограничение каталога.
    private static func initialSaveAttempt(_ candidate: Candidate) -> SourceOffer {
        let assumed = Self.assumed(candidate)
        guard candidate.provider == .zaycev else { return assumed }
        return SourceOffer(
            candidate: candidate, saveQuality: SourceQuality(codec: .mp3, kbps: 0),
            streamQuality: assumed.streamQuality)
    }

    /// Предложение под видом строки: название, артист, альбом и обложка — как в строке, которую видел пользователь;
    /// источник, id и длительность — свои.
    public static func saving(_ offer: SourceOffer, as display: Candidate) -> SourceOffer {
        guard offer.candidate.id != display.id else { return offer }
        var candidate = offer.candidate
        candidate.title = display.title
        candidate.artist = display.artist ?? candidate.artist
        candidate.album = display.album ?? candidate.album
        candidate.thumbnailURL = display.thumbnailURL ?? candidate.thumbnailURL
        candidate.albumBrowseID = display.albumBrowseID
        // Исполнители — строки показа, если её строка исполнителя взята (план 16, решение 9).
        if display.artist != nil { candidate.artists = display.artists }
        return SourceOffer(candidate: candidate, saveQuality: offer.saveQuality, streamQuality: offer.streamQuality,
                           uploader: offer.uploader)
    }

    /// Почему сохранить неоткуда:
    /// - включённый источник есть, но автор запретил скачивание → `downloadNotAllowed`;
    /// - включённых нет вообще → `allDisabled`;
    /// - источник строки без ключа → `notConfigured`, выключен → `disabled`.
    static func reason(_ display: Candidate, offers: [SourceOffer], prefs: SourcePreferences) -> SourceAccessError {
        if let locked = offers.first(where: { prefs.isActive($0.provider) && $0.saveQuality == nil }) {
            return .downloadNotAllowed(locked.provider)
        }
        let searchable = Provider.allCases.filter { $0 != .fileImport && $0 != .mashup }
        guard searchable.contains(where: prefs.isActive) else { return .allDisabled }
        if !prefs.isEnabled(display.provider) { return .disabled(display.provider) }
        if display.provider == .yandex, let refusal = prefs.yandex.refusal { return refusal }
        if !prefs.isActive(display.provider) { return .notConfigured(display.provider) }
        return .noUsableAudio(display.provider)
    }
}
