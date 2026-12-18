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
    public func attempts(for display: Candidate, preferences snapshot: SourcePreferences? = nil,
                         including additional: [SourceOffer] = []) async throws -> [SourceOffer] {
        try await plan(for: display, preferences: snapshot ?? preferences.current, including: additional).offers
    }

    public struct AttemptPlan: Sendable {
        public let offers: [SourceOffer]
        public let searched: Set<Provider>
        public let remainingLookupTime: Double?
    }

    public func plan(for display: Candidate, preferences prefs: SourcePreferences,
                     including additional: [SourceOffer]) async throws -> AttemptPlan {
        let known = book.offers(for: display.id)
        var offers = known ?? [Self.assumed(display)]
        let providersWithFile = Set(offers.filter { $0.saveQuality != nil }.map(\.provider))
        offers += additional.filter { !providersWithFile.contains($0.provider) }
        var usable = offers.filter { prefs.isActive($0.provider) && $0.saveQuality != nil }
        var searched = Set<Provider>()
        var remainingLookupTime: Double?
        if let order = prefs.priorityOrder {
            let best = SourceRanking.forSaving(usable, priority: order).first?.provider
            searched = SourceLookup.higherPriority(than: best, known: offers, order: order)
            let started = ContinuousClock.now
            usable += await lookup(display, skipping: [], prefs: prefs, only: searched)
            let elapsed = (ContinuousClock.now - started).components
            remainingLookupTime = max(0, lookupDeadline - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
        } else if !usable.contains(where: { $0.saveQuality?.lossless == true }),
                  !(known == nil && display.provider == .yandex && !usable.isEmpty),
                  known == nil || usable.isEmpty {
            usable += await lookup(display, skipping: Set(offers.map(\.provider)), prefs: prefs)
        }
        try Task.checkCancellation()
        guard !usable.isEmpty else { throw Self.reason(display, offers: offers, prefs: prefs) }
        let ranked = SourceRanking.forSaving(usable, priority: prefs.priorityOrder)
        return AttemptPlan(offers: ranked.map { Self.saving($0, as: display) }, searched: searched,
                           remainingLookupTime: remainingLookupTime)
    }

    /// План 29: все попытки упали — тот же трек у включённых источников, которых ещё не пробовали (только
    /// подтверждённое совпадение), в порядке сохранения и под видом строки. YouTube под проверкой на робота → Яндекс;
    /// Яндекс без Плюса → YouTube. Ничего — пусто.
    public func fallbacks(for display: Candidate, skipping tried: Set<Provider>,
                          preferences snapshot: SourcePreferences? = nil,
                          including additional: [SourceOffer] = [], alreadySearched: Set<Provider> = [],
                          remainingLookupTime: Double? = nil) async -> [SourceOffer] {
        let prefs = snapshot ?? preferences.current
        var known = additional.filter { prefs.isActive($0.provider) && !tried.contains($0.provider) }
        if prefs.priorityOrder != nil {
            let covered = tried.union(known.map(\.provider))
            known += (book.offers(for: display.id) ?? []).filter {
                prefs.isActive($0.provider) && $0.saveQuality != nil && !covered.contains($0.provider)
            }
        }
        let skipping = tried.union(known.map(\.provider)).union(alreadySearched)
        let found = await lookup(display, skipping: skipping, prefs: prefs, deadline: remainingLookupTime)
        return SourceRanking.forSaving(known + found, priority: prefs.priorityOrder).map { Self.saving($0, as: display) }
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
    func lookup(_ display: Candidate, skipping: Set<Provider>, prefs: SourcePreferences,
                only: Set<Provider>? = nil, deadline: Double? = nil) async -> [SourceOffer] {
        let seconds = deadline ?? lookupDeadline
        guard seconds > 0 else { return [] }
        return await SourceLookup.find(display, among: sources, preferences: prefs, skipping: skipping,
                                       only: only, deadline: seconds) { $0.saveQuality }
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
        case .fileImport, .mashup:
            SourceOffer(candidate: candidate, saveQuality: nil, streamQuality: nil)
        }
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
