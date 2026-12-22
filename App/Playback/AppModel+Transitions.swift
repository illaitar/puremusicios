import Analysis
import AnalysisStore
import Foundation
import Library
import Player
import Settings

/// Переходы по битам (план 12): планировщик стыков и порядок перемешанного и радио поверх кэша анализов
/// (`TransitionLibrary`). Область — «Сводить по битам» и «Новый движок» включены, перемешивание включено или входящий
/// поставлен радио. Анализа нет (или он ещё грузится) — nil: обычный стык без паузы.
extension AppModel {
    /// Переход между соседями очереди; nil — обычный стык.
    func plannedCrossfade(from: QueueEntry, to: QueueEntry) -> Crossfade? {
        guard from.supportsBeatAnalysis, to.supportsBeatAnalysis, canPlanBeatTransition(to: to),
              let outgoing = transitionAnalysis(from.content), let incoming = transitionAnalysis(to.content),
              let plan = TransitionPlanner.plan(from: outgoing, to: incoming,
                                                nudgeCap: Double(settings[.tempoNudgeCap]) / 100) else { return nil }
        return Crossfade(exitSeconds: plan.exitSeconds, entrySeconds: plan.entrySeconds,
                         overlapSeconds: plan.overlapSeconds, outgoingRate: plan.outgoingRate)
    }

    private func canPlanBeatTransition(to: QueueEntry) -> Bool {
        settings[.beatTransitions] && settings[.localEngine] && (player.isShuffled || isRadio(to))
    }

    /// Анализ элемента из кэша: трек — текущей версии файла, поток YouTube — по записи хранилища, скачанной целиком.
    /// nil — нет (трек грузится в фоне; поток не скачан или ещё считается).
    func transitionAnalysis(_ content: QueueEntry.Content) -> TrackAnalysis? {
        switch content {
        case .track(let track):
            return track.isPodcast ? nil : transitions.analysis(for: track)     // план 26: подкаст — без перехода
        case .stream(let request):
            return Self.youtubeVideoID(request.id).flatMap { transitions.streamAnalysis(videoID: $0) }
        }
    }

    /// Признаки для порядка — только у треков библиотеки: потоки стоят на своих местах (окно радио плана 19).
    func transitionTraits(_ content: QueueEntry.Content) -> TransitionTraits? {
        guard case .track(let track) = content, !track.isPodcast else { return nil }
        return transitions.traits(trackID: track.id)
    }

    /// Пачка радио — в порядок по тональности, темпу и энергии (`HarmonicOrder`), до постановки в очередь.
    /// previous — что играет перед пачкой.
    func arrangeRadio(_ contents: [QueueEntry.Content], after previous: QueueEntry.Content?) -> [QueueEntry.Content] {
        guard settings[.beatTransitions], settings[.localEngine] else { return contents }
        return HarmonicOrder.arrange(contents, after: previous.flatMap { transitionTraits($0) },
                                     traits: { transitionTraits($0) })
    }

    /// id видео YouTube из id потока («youtube:<id>»); поток другого источника — nil.
    static func youtubeVideoID(_ id: String) -> String? {
        id.hasPrefix("youtube:") ? String(id.dropFirst("youtube:".count)) : nil
    }

    /// Плеер спрашивает переходы и порядок перемешанного здесь. Настройки сменились — переходы следующих заново.
    /// Анализ потоков впереди — при смене текущего и раз в 10 с игры: о докачке хранилище не извещает.
    func connectTransitions() {
        let player = self.player
        let settings = self.settings
        player.transitionPlanner = { [weak self] from, to in self?.plannedCrossfade(from: from, to: to) }
        player.arrangeShuffled = { [weak self] rest, previous in
            guard let self, settings[.beatTransitions], settings[.localEngine] else { return rest }
            return HarmonicOrder.arrange(rest, after: previous.flatMap { self.transitionTraits($0.content) },
                                         traits: { self.transitionTraits($0.content) })
        }
        Task {
            for await _ in Observations({ (settings[.beatTransitions], settings[.tempoNudgeCap]) }) {
                player.refreshTransitions()
            }
        }
        Task { [weak self] in
            var previous: [String] = []
            var polling: Task<Void, Never>?
            defer {
                polling?.cancel()
                self?.transitions.retainStreamAnalyses(for: [])
            }
            for await videos in Observations({ [weak self] in self?.streamTransitionVideos ?? [] }) {
                guard self != nil else { return }
                guard videos != previous else { continue }
                previous = videos
                polling?.cancel()
                polling = nil
                self?.transitions.retainStreamAnalyses(for: Set(videos))
                guard !videos.isEmpty else { continue }
                polling = Task { [weak self] in
                    while !Task.isCancelled {
                        guard self != nil else { return }
                        self?.prepareStreamAnalyses(videos)
                        try? await Task.sleep(for: .seconds(10))
                    }
                }
            }
        }
    }

    private var streamTransitionVideos: [String] {
        guard player.isPlaying, settings[.beatTransitions], settings[.localEngine],
              let index = player.currentIndex else { return [] }
        return QueueEntry.videoIDsForBeatTransitions(in: player.queue, from: index, repeatMode: player.repeatMode) { _, incoming in
            canPlanBeatTransition(to: incoming)
        }
    }

    /// Анализируем только целиком скачанные потоки, которые нужны для запланированных переходов.
    private func prepareStreamAnalyses(_ videos: [String]) {
        for videoID in videos {
            guard let file = bytes.complete(videoID: videoID) else { continue }
            transitions.prepareStream(videoID: videoID, fileURL: file.fileURL)
        }
    }
}
