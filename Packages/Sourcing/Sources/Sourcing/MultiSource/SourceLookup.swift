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
                    let found = try? await Deadline.run(seconds: deadline) { try await source.lookup(display) }
                    let confirmed = found?.filter { quality($0) != nil && SourcePicker.isConfirmed(display, $0) }
                    let offer = if preferences.priorityOrder != nil {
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
