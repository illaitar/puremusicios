import Foundation
import Core
import Library
import Player
import Presentation
import UIKit

/// План 26: подкасты — продолжение с места остановки, скорость, «прослушано», ручной перевод. Плеер спрашивает
/// приложение: какая скорость у элемента (`rateFor`) и откуда начинать трек (`resumeOffset`); позицию пишет
/// `PodcastWriter` по снимкам плеера (`PodcastProgress`).
extension AppModel {
    /// Плеер глазами продолжения: подкаст ли сейчас текущий, где он, длина файла, играет ли.
    var podcastSnapshot: PodcastProgress.Snapshot {
        guard let track = player.current, track.isPodcast else {
            return PodcastProgress.Snapshot(trackID: nil, elapsed: 0, duration: nil, isPlaying: false)
        }
        let duration = player.nowPlaying?.durationSeconds ?? Double(track.durationMs) / 1_000
        return PodcastProgress.Snapshot(trackID: track.id, elapsed: player.elapsedSeconds, duration: duration,
                                        isPlaying: player.isPlaying)
    }

    func connectPodcasts() {
        let player = self.player
        player.rateFor = { [weak self] entry in
            guard let self, entry.track?.isPodcast == true else { return 1 }
            return self.podcastSpeed
        }
        player.resumeOffset = { [weak self] track in
            guard track.isPodcast, let state = self?.podcastStates[track.id], !state.played else { return nil }
            return state.resumeSeconds
        }
        let paths = self.paths
        let writer = PodcastWriter(store: store, log: { line in DebugLog.appendAsync(line, paths: paths) })
        Task { [weak self] in
            for await snapshot in Observations({ [weak self] in self?.podcastSnapshot }) {
                guard let self, let snapshot else { return }
                writer.send(self.podcastProgress.observe(snapshot))
            }
        }
        // Уход в фон (и выход): дописать, где остановились, — даже если пауза была нажата не в приложении.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                writer.send(self.podcastProgress.flush())
            }
        }
        let store = self.store
        Task { [weak self] in
            await RetryingObservation.run({ store.observePodcastStates() },
                                          onValue: { states in self?.podcastStates = states },
                                          onError: { error in
                                              guard let error else { return }
                                              DebugLog.append("podcast states: \(error)", paths: paths)
                                          })
        }
    }

    // MARK: - Действия

    /// Тап по подкасту: играет он один, с места остановки (прослушанный — с начала).
    func playPodcast(_ track: LibraryTrack) {
        play([track], startAt: 0)
    }

    /// «Перевести в подкасты» / «Вернуть в музыку»: ручной выбор, авто-правило его больше не трогает. Файл не
    /// пережимается («Ужать подкасты» в «Качество и память»).
    func setKind(_ track: LibraryTrack, _ kind: TrackKind) {
        let store = self.store
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try store.setKind(trackID: track.id, kind) }.value
                notice.show(kind == .podcast ? "«\(track.title)» — в подкастах" : "«\(track.title)» — снова музыка")
            } catch {
                notice.show(ErrorText.describe(error, failed: "Не получилось перевести"))
            }
        }
    }

    /// «Отметить прослушанным» / «непрослушанным»: позиция снимается, дальше — с начала.
    func setPodcastPlayed(_ track: LibraryTrack, _ played: Bool) {
        let store = self.store
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try store.setPlayed(trackID: track.id, played, at: Date())
                }.value
            } catch {
                notice.show(ErrorText.describe(error, failed: "Отметка не сохранилась"))
            }
        }
    }

    /// Скорость подкастов (одна на все): играющий подкаст — сразу.
    func setPodcastSpeed(_ speed: Double) {
        podcastSpeed = speed
        PodcastSpeed.store(speed)
        player.refreshPlaybackRate()
    }

    /// «−15 с» / «+30 с»: в пределах трека.
    func skipPodcast(by seconds: Double) {
        let player = self.player
        var target = max(0, player.elapsedSeconds + seconds)
        if let duration = player.nowPlaying?.durationSeconds { target = min(target, max(0, duration - 1)) }
        Task { await player.seek(to: target) }
    }
}
