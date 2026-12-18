import Foundation
import Library
import Player
import Presentation
import Sourcing

/// Радио (план 14). Что играть дальше — решает `RadioStation` (волна YouTube Music без повторов за сессию); здесь —
/// очередь плеера: строка, которая уже в библиотеке, играет файлом, остальное — потоком. Ссылки потоков — тем же
/// путём, что у очереди плана 16 (`connectQueueStreams`): на своём движке поток сразу за играющим треком получает
/// пре-резолв 10b (`StreamLinks.prefetch` → `streamCandidates`), на AVQueuePlayer ссылка добывается, когда поток стал
/// следующим. Поэтому строка потока всегда ложится в `streamCandidates` до постановки.
extension AppModel {
    // MARK: - Станция

    /// «Радио по треку» у строки (поиск, альбом, исполнитель, списки, поток на «Сейчас играет»): строка играет первой
    /// (скачанная — файлом), следом — её волна.
    func startRadio(candidate: Candidate) {
        beginRadio(.track(candidate), first: queueContents(for: [candidate])[0])
    }

    /// «Радио по треку» у трека библиотеки: трек играет первым, волна — от него.
    func startRadio(track: LibraryTrack) {
        beginRadio(.track(radioCandidate(for: track)), first: .track(track))
    }

    /// «Радио исполнителя»: очередь — волна канала (кнопка «Радио» YouTube Music) или, без неё, — от первого трека
    /// «Популярного».
    func startArtistRadio(_ page: ArtistPage) {
        beginRadio(.artist(page), first: nil)
    }

    /// «Выключить радио»: станция кончилась; её строки после текущего уходят из очереди, своё («следующим», «в конец»)
    /// остаётся. Очередь кончается на текущем — «Продолжать похожим» этот конец не подхватывает (`hold`), иначе
    /// радио вернулось бы само.
    func stopRadio() {
        radio.leave()
        let dropped = radioSlots
        radioSlots = []
        guard let index = player.currentIndex, let current = player.currentEntry else { return }
        let keep = player.queue.dropFirst(index + 1).filter { !dropped.contains($0.slot) }.map(\.content)
        Task {
            let placed = await player.replaceUpcoming(with: keep)
            if placed.isEmpty { radio.hold(endKey: current.slot.uuidString) }
        }
    }

    /// Элемент поставлен радио — метка «радио».
    func isRadio(_ entry: QueueEntry?) -> Bool {
        entry.map { radioSlots.contains($0.slot) } ?? false
    }

    /// Пользователь сам выбрал, что играть: станция кончилась, метки «радио» больше не нужны.
    func leaveRadio() {
        radio.leave()
        radioSlots = []
    }

    /// Строки → элементы очереди: уже в библиотеке (тем же видео, псевдонимом или тем же треком с другого источника —
    /// `RadioLibrary`) — файлом; иначе — потоком, строка запоминается: по ней ссылка, пре-резолв, ♥ и «Сохранить».
    func queueContents(for candidates: [Candidate]) -> [QueueEntry.Content] {
        let library = radioLibrary
        return candidates.map { candidate in
            if let track = library.match(candidate, key: libraryKey(for: candidate)) { return .track(track) }
            streamCandidates[candidate.id] = candidate
            return .stream(StreamRequest(candidate))
        }
    }

    /// Индекс библиотеки для `queueContents(for:)`: один на версию `tracks` (сбрасывается в её didSet).
    var radioLibrary: RadioLibrary {
        if let cached = radioLibraryCache { return cached }
        let library = RadioLibrary(tracks)
        radioLibraryCache = library
        return library
    }

    /// Трек библиотеки строкой для радио: с YouTube — его видео; сохранён с другого источника по строке YouTube
    /// (псевдоним) — то видео; иначе строка своего источника (RadioStation найдёт тот же трек на YouTube Music).
    func radioCandidate(for track: LibraryTrack) -> Candidate {
        let anchor = track.provider == .youtube ? nil
            : sources.aliases.anchors(of: track.sourceKey).first { $0.hasPrefix("youtube:") }
                .map { String($0.dropFirst("youtube:".count)) }
        return RadioLibrary.candidate(for: track, youtubeAnchor: anchor)
    }

    /// Старт станции. Первое (если есть): файл звучит сразу — волна встанет за ним; поток ждёт волну (его ссылка тем
    /// временем добывается заранее), чтобы не собираться дважды; уже играет — играет дальше, волна встаёт за ним.
    /// Не вышло — тост с причиной (она же — на «Сейчас играет»).
    func beginRadio(_ seed: RadioSeed, first: QueueEntry.Content?) {
        listening.cancel()
        leaveRadio()
        let playing = first.map(isPlayingNow) ?? false
        if let first, !playing, case .stream(let request) = first,
           let candidate = streamCandidates[request.id], candidate.provider == .youtube {
            let search = sources.search
            Task { await search.prefetchStream(providerID: candidate.providerID) }
        }
        notice.show("\(seed.title): подбираю треки…")
        Task {
            var started = playing
            if let first, !playing, case .track = first {
                await player.play([first], startAt: 0)
                started = true
            }
            switch await radio.start(seed) {
            case .tracks(let found):
                // План 12: пачка — в порядок переходов; играет перед ней то, что звучит, или первое станции.
                let contents = arrangeRadio(queueContents(for: found),
                                            after: started ? player.currentEntry?.content : first)
                if started {
                    radioSlots = Set(await player.replaceUpcoming(with: contents))
                } else {
                    let slots = await player.play((first.map { [$0] } ?? []) + contents, startAt: 0)
                    radioSlots = Set(first == nil ? slots : Array(slots.dropFirst()))
                }
                notice.show(seed.title)
            case .failed(let reason):
                notice.show(reason)
            case .nothing:
                break
            }
        }
    }

    /// Играет (или на паузе) именно это: тот же трек библиотеки или тот же поток.
    private func isPlayingNow(_ content: QueueEntry.Content) -> Bool {
        guard !player.isIdle, let info = player.nowPlaying else { return false }
        switch content {
        case .track(let track): return !info.isStream && info.id == track.id
        case .stream(let request): return info.isStream && info.id == request.id
        }
    }

    // MARK: - Слежение за плеером

    /// Заигравшее — в память радио (не повторять в эту сессию; семена «Продолжать похожим»). Последний элемент очереди
    /// зазвучал (`PlayerEngine.lastEntryKey` — не тишина в конце) — добыть похожее и поставить в конец.
    func connectRadio() {
        let player = self.player
        Task { [weak self] in
            var last: String?
            for await id in Observations({ player.nowPlaying?.id }) {
                guard let self else { return }
                guard let id, id != last else { continue }
                last = id
                if let candidate = self.playedCandidate(id: id) { self.radio.played(candidate) }
            }
        }
        Task { [weak self] in
            for await key in Observations({ player.lastEntryKey }) {
                guard let self else { return }
                guard let key else { continue }
                await self.refillRadio(after: key)
            }
        }
    }

    /// Конец очереди: похожее — в конец (станция — её волна; иначе «Продолжать похожим», если включено). Пока
    /// добывали, пользователь мог включить другое или поставить своё — тогда ставить нечего.
    private func refillRadio(after key: String) async {
        guard case .tracks(let found) = await radio.refill(after: key) else { return }
        guard player.lastEntryKey == key || player.isIdle else { return }
        let slots = await player.enqueue(contentsOf: arrangeRadio(queueContents(for: found),
                                                                  after: player.queue.last?.content))
        radioSlots.formUnion(slots)
    }

    /// Что заиграло — строкой: поток — его строка (очередь, прослушка); трек библиотеки — `radioCandidate(for:)`.
    private func playedCandidate(id: String) -> Candidate? {
        if let candidate = streamCandidates[id] { return candidate }
        if let candidate = listening.current, candidate.id == id { return candidate }
        guard let track = player.current, track.id == id else { return nil }
        return radioCandidate(for: track)
    }
}
