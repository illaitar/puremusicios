import Foundation
import Core

/// Один поиск по всем включённым источникам (решение пользователя 2026-12-06) — для `SearchModel` это обычный
/// `MusicSource`:
/// - первый активный источник списка — основной (YouTube): его ждём без своего срока (свои сроки у него есть);
/// - остальные — параллельно, со сроком `extraDeadline`; не успел или упал — строки без него, причина — в `status`;
/// - текст, который «застолбил» источник (`LinkClaimingSource`, ссылка Bandcamp), уходит только ему, а обычный
///   текст такому источнику не уходит;
/// - строки и их предложения — в `book` (по ним `SourcePicker` и `StreamRouter`);
/// - ничего не нашлось, а источник упал — честная причина первого упавшего (основного).
public struct MultiSourceSearch: MusicSource, StreamPrefetcher, LinkClaimingSource {
    /// Список ждёт самого медленного, а YouTube отвечает примерно за 1 с (спека G1: не больше 8 с на источник).
    public static let defaultExtraDeadline: Double = 3

    let sources: [any OfferSource]
    let preferences: SourcePreferencesBox
    let book: OfferBook
    let status: SourceStatusBoard
    let prefetcher: (any StreamPrefetcher)?
    let extraDeadline: Double

    public init(sources: [any OfferSource], preferences: SourcePreferencesBox, book: OfferBook,
                status: SourceStatusBoard, prefetcher: (any StreamPrefetcher)? = nil,
                extraDeadline: Double = MultiSourceSearch.defaultExtraDeadline) {
        self.sources = sources
        self.preferences = preferences
        self.book = book
        self.status = status
        self.prefetcher = prefetcher
        self.extraDeadline = extraDeadline
    }

    /// Строки в основном от YouTube; resolve у фасада нет — сохранение и прослушка идут через выбор источника.
    public var provider: Provider { .youtube }

    public func search(_ query: String) async throws -> [Candidate] {
        try await searchTracks(query).map(\.display)
    }

    public func resolve(providerID: String) async throws -> ResolvedStream {
        throw SourceError.searchFailed("сохранение идёт через выбор источника")
    }

    /// Какой-нибудь включённый источник отвечает на этот текст сам (ссылка Bandcamp).
    public func claims(_ text: String) -> Bool {
        let prefs = preferences.current
        return sources.contains { prefs.isActive($0.provider) && ($0 as? any LinkClaimingSource)?.claims(text) == true }
    }

    public func searchTracks(_ query: String) async throws -> [MergedTrack] {
        let prefs = preferences.current
        let active = sources.filter { prefs.isActive($0.provider) }
        guard !active.isEmpty else { throw SourceAccessError.allDisabled }
        let claimed = active.filter { ($0 as? any LinkClaimingSource)?.claims(query) == true }
        let asked = claimed.isEmpty ? active.filter { !($0 is any LinkClaimingSource) } : claimed
        guard !asked.isEmpty else { return [] }

        let deadline = extraDeadline
        let results = await withTaskGroup(of: (Int, Result<[SourceOffer], Error>).self) { group in
            for (index, source) in asked.enumerated() {
                group.addTask {
                    do {
                        let offers = index == 0
                            ? try await source.searchOffers(query)
                            : try await Deadline.run(seconds: deadline) { try await source.searchOffers(query) }
                        return (index, .success(offers))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var out = [Result<[SourceOffer], Error>](repeating: .success([]), count: asked.count)
            for await (index, result) in group { out[index] = result }
            return out
        }
        try Task.checkCancellation()

        var lists: [[SourceOffer]] = []
        var failures: [Error] = []
        for (source, result) in zip(asked, results) {
            switch result {
            case .success(let offers):
                status.record(source.provider, error: nil)
                lists.append(offers)
            case .failure(let error):
                lists.append([])
                // Отмена — не сбой источника: поиск перезапросили или ушли с вкладки.
                if error is CancellationError || (error as? URLError)?.code == .cancelled { continue }
                status.record(source.provider, error: error)
                failures.append(SourceAccessError.surface(error, provider: source.provider))
            }
        }
        let merged = SourceMerge.merge(query: query, lists: lists)
        if merged.isEmpty, let first = failures.first { throw first }
        book.record(merged)
        return merged
    }

    /// Пре-резолв (SearchModel, первые строки): только строки YouTube и только при включённом YouTube.
    /// Строка другого источника лежит в книге под своим ключом — её не трогаем; подсказок в книге нет, они YouTube.
    public func prefetchStream(providerID: String) async {
        guard let prefetcher, shouldPrefetchYouTube(providerID: providerID) else { return }
        await prefetcher.prefetchStream(providerID: providerID)
    }

    /// План 19: то же правило, что у ссылок: только строки YouTube и только при включённом YouTube.
    public func prefetchHead(providerID: String) async {
        guard let prefetcher, shouldPrefetchYouTube(providerID: providerID) else { return }
        await prefetcher.prefetchHead(providerID: providerID)
    }

    public func shouldPrefetchYouTube(providerID: String) -> Bool {
        let prefs = preferences.current
        guard prefs.isActive(.youtube) else { return false }
        let foreign = Provider.allCases.contains { $0 != .youtube && book.offers(for: "\($0.rawValue):\(providerID)") != nil }
        guard !foreign else { return false }
        guard let order = prefs.priorityOrder,
              let offers = book.offers(for: "youtube:\(providerID)") else { return true }
        let playable = offers.filter { prefs.isActive($0.provider) && $0.streamQuality != nil }
        return SourceRanking.forStreaming(playable, priority: order).first?.provider == .youtube
    }
}
