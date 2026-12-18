import Foundation
import Synchronization
import Core
import Library
import Sourcing

/// Состояние сохранения строки и источник, из которого оно сейчас идёт (для причины по-русски).
public struct RoutedState: Equatable, Sendable {
    public var state: DownloadState
    public var provider: Provider

    public init(state: DownloadState, provider: Provider) {
        self.state = state
        self.provider = provider
    }
}

/// Сохранение строки единого списка из лучшего источника (решение пользователя 2026-12-06):
/// - трек уже в библиотеке под ключом строки или под ключом, с которого строку сохраняли (`SourceAliases`), —
///   сразу .done;
/// - порядок попыток — `SourcePicker`; у каждого источника своя `DownloadQueue` (resolve → fetch → pack → commit);
/// - сбой — следующий источник (обычно YouTube); дальше не пробуем только при «нет места» и сбое записи в базу;
/// - план 29: упали все — короткий поиск того же трека у включённых источников, которых ещё не пробовали
///   (`SourcePicker.fallbacks`, только подтверждённое), и те же попытки: YouTube под проверкой на робота → Яндекс,
///   Яндекс без Плюса → YouTube;
/// - «Остановить» (трек, группа, всё — `SaveBoard`) гасит текущую попытку в её очереди, и следующий источник
///   уже не пробуется: остановка — не сбой;
/// - сохранилось с другого источника — строка запоминает ключ трека (✓ и «Слушать» из библиотеки).
public actor SaveRouter {
    let queues: [Provider: DownloadQueue]
    let picker: SourcePicker
    let aliases: SourceAliases
    let store: LibraryStore
    /// Стоит ли пауза сети YouTube (`YouTubeBlock`): фоновая задача YouTube тогда идёт сразу в Яндекс или откладывается.
    let youtubeBlocked: @Sendable () -> Bool

    /// Группа фоновых задач очереди загрузок (`DownloadJobs.group`): только им при паузе YouTube не пробуют YouTube.
    public static let backgroundGroup = "download-jobs"

    /// Идущее сохранение строки: группа («Скачать альбом», «Скачать всё»), текущая попытка (источник и ключ
    /// в его очереди), остановлено ли.
    struct Run {
        let token = UUID()
        let group: String?
        var current: (provider: Provider, key: String)?
        var stopped = false
    }

    /// Идущие сохранения по ключу строки (Candidate.id).
    var runs: [String: Run] = [:]
    /// Чей сбой у строки последний: доска сохранений называет источник в причине и читает это без ожидания актора.
    let failures = Mutex<[String: Provider]>([:])

    public init(queues: [Provider: DownloadQueue], picker: SourcePicker, aliases: SourceAliases, store: LibraryStore,
                youtubeBlocked: @escaping @Sendable () -> Bool = { false }) {
        self.youtubeBlocked = youtubeBlocked
        self.queues = queues
        self.picker = picker
        self.aliases = aliases
        self.store = store
    }

    /// Состояния одной строки; поток заканчивается после .done, .failed или .cancelled.
    /// group — «Скачать альбом», «Скачать всё»: очередь ставит такие треки после одиночных ⤓ и гасит их группой.
    public func save(_ display: Candidate, group: String? = nil) -> AsyncStream<RoutedState> {
        let (stream, continuation) = AsyncStream.makeStream(of: RoutedState.self)
        start(display, group: group, emit: { continuation.yield($0) }, finish: { continuation.finish() })
        return stream
    }

    /// То же без источника — для доски сохранений (`SaveBoard.Downloads.router`); чей сбой — `failedProvider(of:)`.
    public func states(_ display: Candidate, group: String? = nil) -> AsyncStream<DownloadState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DownloadState.self)
        start(display, group: group, emit: { continuation.yield($0.state) }, finish: { continuation.finish() })
        return stream
    }

    /// «Скачать из другого источника…»: ровно этот кандидат и ровно из его источника — без тихого выбора и отката
    /// (выбрал пользователь). `trackID` — трек, чей звук он заменяет (`DownloadQueue.replace`); nil — обычное
    /// сохранение новым треком (ожидающий: вызывающий закрепит его за сохранённым). «Остановить» — как у любой строки
    /// (`cancel(candidateID:)`). Готово — псевдонимы: прежний ключ трека (`anchor`; у замены по умолчанию — ключ его
    /// паспорта) и строки, что вели к нему, ведут к новому источнику; ✓ и «Слушать» у прежней строки остаются.
    public func exact(_ candidate: Candidate, replacing trackID: String?, anchor: String? = nil)
        -> AsyncStream<DownloadState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DownloadState.self)
        let entry = Run(group: nil)
        runs[candidate.id] = entry
        failures.withLock { $0[candidate.id] = nil }
        Task {
            await self.runExact(candidate, trackID: trackID, anchor: anchor, token: entry.token) { state in
                if case .failed = state { self.noteFailure(candidate.provider, for: candidate.id) }
                continuation.yield(state)
            }
            if runs[candidate.id]?.token == entry.token { runs[candidate.id] = nil }
            continuation.finish()
        }
        return stream
    }

    func runExact(_ candidate: Candidate, trackID: String?, anchor: String?, token: UUID,
                  emit: @Sendable (DownloadState) -> Void) async {
        guard let queue = queues[candidate.provider] else {
            emit(.failed(.sourcesDisabled))
            return
        }
        let previous = anchor ?? trackID.flatMap { try? store.audioReplaceTarget(trackID: $0)?.sourceKey }
        let states: AsyncStream<DownloadState>
        let key: String
        if let trackID {
            states = await queue.replace(candidate, trackID: trackID)
            key = DownloadQueue.replaceKey(candidateID: candidate.id, trackID: trackID)
        } else {
            // Ожидающий: его собственная загрузка могла записаться за миг до «стопа» — тогда этот звук заменит его
            // звук (проверка — в транзакции записи), второго трека не будет.
            states = await queue.save(candidate, supersedes: anchor)
            key = candidate.id
        }
        if runs[candidate.id]?.token == token { runs[candidate.id]?.current = (candidate.provider, key) }
        if stopped(candidate.id, token) { await queue.cancel(candidateID: key) }
        for await state in states {
            if case .done(let saved) = state, let details = try? store.trackDetails(id: saved) {
                let savedKey = "\(details.provider.rawValue):\(details.providerID)"
                if let previous { aliases.retarget(from: previous, to: savedKey) }
                // Источник отдал другой выпуск (Яндекс без прав на запрошенный): строка кандидата ведёт к нему.
                if savedKey != candidate.id { aliases.set(candidate.id, to: savedKey) }
                DebugLog.append("exact \(candidate.id) track=\(saved) key=\(savedKey) from=\(previous ?? "—")",
                                paths: store.paths)
            }
            emit(state)
        }
    }

    /// «Остановить» строку: текущая попытка гасится в своей очереди, следующий источник не пробуется.
    public func cancel(candidateID: String) async {
        guard runs[candidateID] != nil else { return }
        runs[candidateID]?.stopped = true
        if let current = runs[candidateID]?.current {
            await queues[current.provider]?.cancel(candidateID: current.key)
        }
    }

    /// «Остановить» группу: её строки и её треки во всех очередях.
    public func cancel(group: String) async {
        for (id, entry) in runs where entry.group == group { runs[id]?.stopped = true }
        for queue in queues.values { await queue.cancel(group: group) }
    }

    public func cancelAll() async {
        for id in runs.keys { runs[id]?.stopped = true }
        for queue in queues.values { await queue.cancelAll() }
    }

    /// Источник последнего сбоя строки; nil — сбоя не было.
    public nonisolated func failedProvider(of displayID: String) -> Provider? {
        failures.withLock { $0[displayID] }
    }

    /// Запись в `runs` — сразу, до первого ожидания: «Остановить», нажатый следом, её застанет.
    func start(_ display: Candidate, group: String?, emit: @escaping @Sendable (RoutedState) -> Void,
               finish: @escaping @Sendable () -> Void) {
        let entry = Run(group: group)
        runs[display.id] = entry
        failures.withLock { $0[display.id] = nil }
        Task {
            await self.run(display, token: entry.token, group: group) { routed in
                if case .failed = routed.state { self.noteFailure(routed.provider, for: display.id) }
                emit(routed)
            }
            if runs[display.id]?.token == entry.token { runs[display.id] = nil }
            finish()
        }
    }

    nonisolated func noteFailure(_ provider: Provider, for displayID: String) {
        failures.withLock { $0[displayID] = provider }
    }

    func run(_ display: Candidate, token: UUID, group: String?, emit: @Sendable (RoutedState) -> Void) async {
        if let saved = existing(display) {
            emit(RoutedState(state: .done(trackID: saved.trackID), provider: saved.provider))
            return
        }
        emit(RoutedState(state: .resolving, provider: display.provider))
        let prefs = picker.currentPreferences
        let blocked = display.provider == .youtube && group == Self.backgroundGroup && youtubeBlocked()
        if prefs.priorityOrder != nil {
            await runManual(display, token: token, group: group, preferences: prefs, blocked: blocked, emit: emit)
            return
        }
        if blocked {
            await runDuringBlock(display, token: token, group: group, preferences: prefs, emit: emit)
            return
        }
        let attempts: [SourceOffer]
        do {
            attempts = try await picker.attempts(for: display, preferences: prefs)
        } catch let error as SourceAccessError {
            emit(RoutedState(state: .failed(DownloadFailure(access: error)), provider: error.provider ?? display.provider))
            return
        } catch {
            emit(RoutedState(state: .failed(DownloadFailure(error)), provider: display.provider))
            return
        }
        var last = RoutedState(state: .failed(.sourceUnavailable), provider: display.provider)
        var tried = Set<Provider>()
        switch await tryOffers(attempts, display: display, token: token, group: group, tried: &tried, last: &last,
                               emit: emit) {
        case .finished: return
        case .exhausted: break
        }
        // Все упали (не «нет места», не запись, не остановка) — тот же трек у тех, кого ещё не пробовали.
        var more: [SourceOffer] = []
        if !tried.contains(.yandex), let mapped = mappedYandexOffer(for: display, preferences: prefs) {
            more = [mapped]
        }
        more += await picker.fallbacks(for: display, skipping: tried.union(more.map(\.provider)),
                                       preferences: prefs)
        more = more.filter { queues[$0.provider] != nil }
        if !more.isEmpty, !stopped(display.id, token) {
            DebugLog.append("save \(display.id) fallback after=\(tried.map(\.rawValue).sorted().joined(separator: ",")) "
                            + "to=\(more.map(\.provider.rawValue).joined(separator: ","))", paths: store.paths)
            if case .finished = await tryOffers(more, display: display, token: token, group: group, tried: &tried,
                                                last: &last, emit: emit) { return }
        }
        emit(last)
    }

    private func runManual(_ display: Candidate, token: UUID, group: String?, preferences: SourcePreferences,
                           blocked: Bool, emit: @Sendable (RoutedState) -> Void) async {
        let available = Set(queues.keys)
        let eligible = blocked ? available.intersection([.yandex, .soundcloud]) : available
        let mapped = mappedYandexOffer(for: display, preferences: preferences)
        guard var choices = picker.manualAttempts(for: display, preferences: preferences,
                                                  including: [mapped].compactMap { $0 }, only: eligible) else { return }
        let reason = picker.unavailableReason(for: display, preferences: preferences)
        let blockedState = RoutedState(state: .failed(.youtubeBlocked), provider: .youtube)
        var last = RoutedState(state: .failed(DownloadFailure(access: reason)), provider: reason.provider ?? display.provider)
        var tried = Set<Provider>()
        while !stopped(display.id, token) {
            let offers = await choices.next().map { SourcePicker.saving($0, as: display) }
            if offers.isEmpty { break }
            if case .finished = await tryOffers(offers, display: display, token: token, group: group, tried: &tried,
                                               last: &last, emit: emit) { return }
        }
        if stopped(display.id, token) {
            emit(RoutedState(state: .cancelled, provider: last.provider))
        } else {
            emit(blocked ? blockedState : last)
        }
    }

    /// Пауза сети YouTube, фоновая задача строки YouTube: YouTube не трогаем. Сначала известный Яндекс (сопоставление
    /// импорта); не он или не отдал — один короткий поиск уверенного совпадения у Яндекса (если ещё не пробовали)
    /// и SoundCloud (план 30), попытки по порядку сохранения, под видом строки. Ничего — итог «YouTube не пускает»:
    /// задача откладывается без траты попытки, как раньше.
    func runDuringBlock(_ display: Candidate, token: UUID, group: String?, preferences: SourcePreferences,
                        emit: @Sendable (RoutedState) -> Void) async {
        let walled = RoutedState(state: .failed(.youtubeBlocked), provider: .youtube)
        var tried = Set<Provider>()
        var last = walled
        let mapped = mappedYandexOffer(for: display, preferences: preferences)
        if queues[.yandex] != nil, let mapped {
            DebugLog.append("save \(display.id) youtube paused, via=\(mapped.candidate.id)", paths: store.paths)
            if case .finished = await tryOffers([mapped], display: display, token: token, group: group, tried: &tried,
                                                last: &last, emit: emit) { return }
        }
        var wanted = Set<Provider>()
        if queues[.yandex] != nil, preferences.isActive(.yandex), !tried.contains(.yandex) { wanted.insert(.yandex) }
        if queues[.soundcloud] != nil, preferences.isActive(.soundcloud) { wanted.insert(.soundcloud) }
        guard !wanted.isEmpty else {
            emit(walled)
            return
        }
        let offers = await picker.fallbacks(for: display, skipping: Set(Provider.allCases).subtracting(wanted),
                                            preferences: preferences)
            .filter { wanted.contains($0.provider) }
        guard !offers.isEmpty else {
            emit(walled)
            return
        }
        DebugLog.append("save \(display.id) youtube paused, via=\(offers.map(\.candidate.id).joined(separator: ","))",
                        paths: store.paths)
        switch await tryOffers(offers, display: display, token: token, group: group, tried: &tried, last: &last,
                               emit: emit) {
        case .finished: return
        case .exhausted: emit(walled)
        }
    }

    /// Трек Яндекса, с которым строка YouTube сопоставлена при импорте (план 09), как предложение под видом строки.
    /// Только при работающем Яндексе; нет сопоставления — nil.
    func mappedYandexOffer(for display: Candidate, preferences: SourcePreferences) -> SourceOffer? {
        guard display.provider == .youtube, preferences.isActive(.yandex),
              let track = try? store.yandexTrack(mappedTo: display.provider, providerID: display.providerID)
        else { return nil }
        let offer = SourceOffer(candidate: Candidate(yandex: track), saveQuality: .yandexExpected,
                                streamQuality: .yandexExpected)
        return SourcePicker.saving(offer, as: display)
    }

    enum Outcome { case finished, exhausted }

    /// Попытки по порядку. `.finished` — итог уже отдан (сохранено, остановлено, «нет места», сбой записи);
    /// `.exhausted` — все упали, последний сбой в `last`.
    func tryOffers(_ offers: [SourceOffer], display: Candidate, token: UUID, group: String?, tried: inout Set<Provider>,
                   last: inout RoutedState, emit: @Sendable (RoutedState) -> Void) async -> Outcome {
        for offer in offers {
            guard let queue = queues[offer.provider] else { continue }
            // Остановили (в том числе пока выбирался источник) — следующий не пробуем.
            if stopped(display.id, token) {
                emit(RoutedState(state: .cancelled, provider: offer.provider))
                return .finished
            }
            tried.insert(offer.provider)
            let states = await queue.save(offer.candidate, group: group)
            if runs[display.id]?.token == token { runs[display.id]?.current = (offer.provider, offer.candidate.id) }
            // «Остановить» пришёл, пока очередь принимала трек, — гасим и его.
            if stopped(display.id, token) { await queue.cancel(candidateID: offer.candidate.id) }
            var terminal: DownloadState?
            for await state in states {
                if state.isActive {
                    emit(RoutedState(state: state, provider: offer.provider))
                } else {
                    terminal = state
                }
            }
            switch terminal {
            case .done(let trackID)?:
                // Паспорт мог получить другой id у того же источника (Яндекс: выпуск без прав заменён другим): ключи
                // строки и предложения указывают на фактический.
                var saved = offer.candidate.id
                if let details = try? store.trackDetails(id: trackID) {
                    saved = "\(details.provider.rawValue):\(details.providerID)"
                }
                if saved != offer.candidate.id {
                    DebugLog.append("save \(offer.candidate.id) saved as \(saved) (другой выпуск)", paths: store.paths)
                    aliases.set(offer.candidate.id, to: saved)
                }
                if saved == display.id {
                    aliases.remove(display.id)
                } else {
                    aliases.set(display.id, to: saved)
                }
                emit(RoutedState(state: .done(trackID: trackID), provider: offer.provider))
                return .finished
            case .cancelled?:
                // Остановка — не сбой: другой источник не пробуем.
                emit(RoutedState(state: .cancelled, provider: offer.provider))
                return .finished
            case .failed(let failure)?:
                let failed = RoutedState(state: .failed(failure), provider: offer.provider)
                if failure == .noSpace || failure == .commitFailed {
                    emit(failed)
                    return .finished
                }
                // Стена сети YouTube важнее сбоя запасного: итог «YouTube не пускает» — задача загрузки отложится
                // до конца паузы, а не сгорит на причине запасного источника.
                if last.state != .failed(.youtubeBlocked) { last = failed }
            default:
                // Очередь закрыла поток без итога — так быть не должно; пробуем следующий источник.
                continue
            }
        }
        return .exhausted
    }

    /// Остановлена ли эта попытка строки (её место заняла новая — тоже).
    func stopped(_ id: String, _ token: UUID) -> Bool {
        guard let entry = runs[id], entry.token == token else { return true }
        return entry.stopped
    }

    /// Трек строки уже в библиотеке: под её ключом или под ключом, с которого её сохраняли. Ключ-сирота (трек
    /// удалили) забывается.
    func existing(_ display: Candidate) -> (trackID: String, provider: Provider)? {
        if let id = trackID(display.id) { return (id, display.provider) }
        guard let target = aliases.target(of: display.id) else { return nil }
        if let id = trackID(target), let provider = Self.provider(of: target) { return (id, provider) }
        aliases.remove(display.id)
        return nil
    }

    /// Сбой базы здесь не страшен: `DownloadQueue.run` проверит снова и честно скажет `commitFailed`.
    func trackID(_ key: String) -> String? {
        guard let provider = Self.provider(of: key) else { return nil }
        let providerID = String(key.dropFirst(provider.rawValue.count + 1))
        return try? store.trackID(provider: provider, providerID: providerID)
    }

    /// «archive:id/файл.flac» → `.archive`.
    static func provider(of key: String) -> Provider? {
        key.split(separator: ":", maxSplits: 1).first.flatMap { Provider(rawValue: String($0)) }
    }
}
