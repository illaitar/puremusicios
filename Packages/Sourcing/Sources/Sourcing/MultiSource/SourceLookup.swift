import Core

/// Короткое сопоставление одного трека у доступных площадок.
enum SourceLookup {
    static func higherPriority(
        than best: Provider?, known: [SourceOffer], order: [Provider]
    ) -> Set<Provider> {
        let higher = order.prefix { $0 != best }
        return Set(higher).subtracting(known.map(\.provider))
    }

    static func find(
        _ display: Candidate, among sources: [any OfferSource], preferences: SourcePreferences,
        skipping: Set<Provider> = [], only: Set<Provider>? = nil, deadline: Double,
        quality: @escaping @Sendable (SourceOffer) -> SourceQuality?
    ) async -> [SourceOffer] {
        let targets = sources.filter {
            preferences.isActive($0.provider) && !skipping.contains($0.provider)
                && (only?.contains($0.provider) ?? true) && !($0 is any LinkClaimingSource)
        }
        guard !targets.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, SourceOffer?).self) { group in
            for (index, source) in targets.enumerated() {
                group.addTask {
                    let found = try? await Deadline.run(seconds: deadline) {
                        try await source.lookup(display)
                    }
                    let confirmed = found?.filter {
                        quality($0) != nil && SourcePicker.isConfirmed(display, $0)
                    }
                    let offer =
                        if preferences.priorityOrder != nil {
                            confirmed?.max { (quality($0)?.tier ?? 0) < (quality($1)?.tier ?? 0) }
                        } else {
                            confirmed?.first
                        }
                    return (index, offer)
                }
            }
            var results = [SourceOffer?](repeating: nil, count: targets.count)
            for await (index, offer) in group { results[index] = offer }
            return results.compactMap { $0 }
        }
    }
}

/// Общий бюджет сопоставления и порядок попыток одного файла или потока.
public struct SourceAttempts: Sendable {
    let display: Candidate
    let sources: [any OfferSource]
    let preferences: SourcePreferences
    let order: [Provider]
    let use: Use
    let only: Set<Provider>?
    private var offers: [SourceOffer]
    private var remainingTime: Double
    private var searched = Set<Provider>()
    private var tried = Set<Provider>()

    enum Use: Sendable {
        case file, stream

        func quality(_ offer: SourceOffer) -> SourceQuality? {
            switch self {
            case .file: offer.saveQuality
            case .stream: offer.streamQuality
            }
        }
    }

    init(
        display: Candidate, offers: [SourceOffer], sources: [any OfferSource],
        preferences: SourcePreferences,
        order: [Provider], use: Use, only: Set<Provider>? = nil, deadline: Double
    ) {
        self.display = display
        self.offers = offers
        self.sources = sources
        self.preferences = preferences
        self.order = order
        self.use = use
        self.only = only
        remainingTime = deadline
    }

    /// Площадки между последней попыткой и первой известной проверяются до перехода к ней.
    public mutating func next() async -> [SourceOffer] {
        let ranked = await prepareKnown()
        guard let provider = ranked.first?.provider else { return [] }
        tried.insert(provider)
        return ranked.prefix { $0.provider == provider }.map { $0 }
    }

    mutating func prepareKnown() async -> [SourceOffer] {
        let ranked = availableOffers()
        guard remainingTime > 0, !Task.isCancelled else { return ranked }
        let higher = SourceLookup.higherPriority(
            than: ranked.first?.provider, known: offers, order: order
        )
        .subtracting(searched)
        let targets = only.map { higher.intersection($0) } ?? higher
        guard !targets.isEmpty else { return ranked }
        let quality = use
        let started = ContinuousClock.now
        let found = await SourceLookup.find(
            display, among: sources, preferences: preferences, only: targets,
            deadline: remainingTime
        ) { quality.quality($0) }
        let elapsed = (ContinuousClock.now - started).components
        remainingTime -= Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        searched.formUnion(targets)
        offers += found
        return availableOffers()
    }

    private func availableOffers() -> [SourceOffer] {
        let usable = offers.filter {
            use.quality($0) != nil && preferences.isActive($0.provider)
                && !tried.contains($0.provider) && (only?.contains($0.provider) ?? true)
        }
        switch use {
        case .file: return SourceRanking.forSaving(usable, priority: order)
        case .stream: return SourceRanking.forStreaming(usable, priority: order)
        }
    }
}
