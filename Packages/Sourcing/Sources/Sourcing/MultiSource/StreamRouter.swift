import Foundation
import Core

/// Поток, который включился, и чей он.
public struct RoutedStream: Equatable, Sendable {
    public var stream: PlayableStream
    /// Кандидат источника, чей поток играет (у строки YouTube это может быть трек Archive).
    public var candidate: Candidate

    public init(stream: PlayableStream, candidate: Candidate) {
        self.stream = stream
        self.candidate = candidate
    }

    public var provider: Provider { candidate.provider }
}

/// Откуда слушать строку по тапу: YouTube, если только у другого источника не известен поток лучше (решение
/// пользователя 2026-12-06: MP3 320 с Archive лучше AAC ≈ 129, VBR ≈ 185 — нет). Яндекс — всегда последним
/// (план 29): движок настроен на YouTube, MP3 Яндекса играет AVPlayer, если остальные не включились. Лишних запросов нет: только
/// предложения строки из последнего поиска. Не включился поток первого — следующий; отмена — сразу наружу.
public struct StreamRouter: Sendable {
    let sources: [any OfferSource]
    let preferences: SourcePreferencesBox
    let book: OfferBook
    let lookupDeadline: Double

    public init(sources: [any OfferSource], preferences: SourcePreferencesBox, book: OfferBook,
                lookupDeadline: Double = 2) {
        self.sources = sources
        self.preferences = preferences
        self.book = book
        self.lookupDeadline = lookupDeadline
    }

    public func choices(for display: Candidate) -> [SourceOffer] {
        let prefs = preferences.current
        return Self.ordered(known(for: display), prefs: prefs)
    }

    public func playableStream(for display: Candidate, allowPriorityLookup: Bool = true) async throws -> RoutedStream {
        let prefs = preferences.current
        let known = known(for: display)
        let ordered = Self.ordered(known, prefs: prefs)
        var lastError = Self.unavailableReason(for: display, prefs: prefs)
        if allowPriorityLookup, let order = prefs.priorityOrder {
            let providers = Set(sources.map(\.provider))
            var choices = SourceAttempts(display: display, offers: known, sources: sources, preferences: prefs,
                                         order: order, use: .stream, only: providers, deadline: lookupDeadline)
            while true {
                let offers = await choices.next()
                try Task.checkCancellation()
                guard !offers.isEmpty else { throw lastError }
                do {
                    return try await resolve(offers, initialError: lastError)
                } catch {
                    if Self.cancelled(error) { throw error }
                    lastError = error
                }
            }
        }
        return try await resolve(ordered, initialError: lastError)
    }

    private func resolve(_ offers: [SourceOffer], initialError: Error) async throws -> RoutedStream {
        var lastError = initialError
        for offer in offers {
            try Task.checkCancellation()
            guard let source = sources.first(where: { $0.provider == offer.provider }) else { continue }
            do {
                let stream = try await source.playableStream(providerID: offer.candidate.providerID)
                return RoutedStream(stream: stream, candidate: offer.candidate)
            } catch {
                if Self.cancelled(error) { throw error }
                lastError = SourceAccessError.surface(error, provider: offer.provider)
            }
        }
        throw lastError
    }

    private static func unavailableReason(for display: Candidate, prefs: SourcePreferences) -> Error {
        if !prefs.isEnabled(display.provider) { return SourceAccessError.disabled(display.provider) }
        if display.provider == .yandex, let refusal = prefs.yandex.refusal { return refusal }
        if !prefs.isActive(display.provider) { return SourceAccessError.notConfigured(display.provider) }
        return SourceAccessError.notStreamable(display.provider)
    }

    private static func cancelled(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func known(for display: Candidate) -> [SourceOffer] {
        book.offers(for: display.id) ?? [SourcePicker.assumed(display)]
    }

    /// Для подготовки очереди: запрос к новой площадке откладывается до запуска трека.
    public func needsPriorityLookup(for display: Candidate) -> Bool {
        needsPriorityLookup(for: display, prefs: preferences.current)
    }

    private func needsPriorityLookup(for display: Candidate, prefs: SourcePreferences) -> Bool {
        guard let order = prefs.priorityOrder else { return false }
        let offers = known(for: display)
        let higher = SourceLookup.higherPriority(than: Self.ordered(offers, prefs: prefs).first?.provider,
                                                known: offers, order: order)
        return sources.contains {
            higher.contains($0.provider) && prefs.isActive($0.provider) && !($0 is any LinkClaimingSource)
        }
    }

    public func prefersCachedYouTube(for display: Candidate) -> Bool {
        let prefs = preferences.current
        guard prefs.priorityOrder != nil else { return true }
        let knownProvider = Self.ordered(known(for: display), prefs: prefs).first?.provider
        return (knownProvider == nil || knownProvider == .youtube) && !needsPriorityLookup(for: display, prefs: prefs)
    }

    private static func ordered(_ offers: [SourceOffer], prefs: SourcePreferences) -> [SourceOffer] {
        SourceRanking.forStreaming(offers.filter { prefs.isActive($0.provider) && $0.streamQuality != nil },
                                   priority: prefs.priorityOrder)
    }
}
