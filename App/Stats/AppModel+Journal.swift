import AVFoundation
import Foundation
import Library
import Player
import Presentation
import Sourcing

/// Журнал прослушиваний и библиотека (план 03): события плеера — в `ListeningJournal` (только то, что видно
/// приложению: что текущее, играет ли, позиция; звонок и Siri — уведомление аудиосессии), «Недавнее» для Главной,
/// поиск в «Моё».
extension AppModel {
    // MARK: - Журнал

    /// Плеер глазами журнала: место очереди (повтор того же трека — новое прослушивание), что звучит, откуда.
    var journalSnapshot: JournalSnapshot {
        guard let info = player.nowPlaying else { return JournalSnapshot(item: nil, isPlaying: false, elapsed: 0) }
        let entry = player.currentEntry
        let source: PlaySource = isRadio(entry) ? .radio : (info.isStream ? .stream : .library)
        let artworkURL: URL? = if case .remote(let url) = info.artwork { url } else { nil }
        let instance = entry?.slot.uuidString ?? info.id
        let item = JournalItem(instance: instance,
                               trackID: info.isStream ? nil : info.id, streamID: info.isStream ? info.id : nil,
                               title: info.title, artist: info.artist, album: info.album, artworkURL: artworkURL,
                               durationSeconds: info.durationSeconds, source: source,
                               endSeconds: player.handoffSeconds,   // план 12: переход отдаёт место раньше конца
                               context: statsContext(entry: entry, instance: instance),
                               route: listeningRoute)               // план 21 (AppModel+Stats)
        return JournalSnapshot(item: item, isPlaying: player.isPlaying, elapsed: player.elapsedSeconds)
    }

    /// Журнал следит за плеером (тик позиции, пауза, смена трека) и за перебиванием звонком или Siri, отключением
    /// наушников; «Недавнее» — подписка на журнал.
    func connectJournal() {
        let journal = self.journal
        Task { [weak self] in
            for await snapshot in Observations({ [weak self] in self?.journalSnapshot }) {
                guard let snapshot else { return }
                journal.observe(snapshot)
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                               queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw.flatMap(AVAudioSession.InterruptionType.init) == .began else { return }
            MainActor.assumeIsolated { journal.interrupted() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                               queue: .main) { note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { journal.interrupted() }
        }
        let store = self.store
        Task { [weak self] in
            await RetryingObservation.run({ store.observeRecentPlays(limit: 50) },
                                          onValue: { recent in self?.recentPlays = recent },
                                          onError: { error in
                                              self?.recentError = error.map {
                                                  ErrorText.describe($0, failed: "Журнал прослушиваний не читается")
                                              }
                                          })
        }
    }

    // MARK: - «Недавнее»

    /// Тап по плитке «Недавнего»: очередь — всё «Недавнее» (треки файлом, потоки потоком), с этой плитки.
    func playRecent(_ items: [RecentPlay], startAt index: Int) {
        guard items.indices.contains(index) else { return }
        var contents: [QueueEntry.Content] = []
        var start = 0
        for (i, recent) in items.enumerated() {
            let content: QueueEntry.Content
            switch recent.item {
            case .track(let track):
                content = .track(track)
            case .stream(let stream):
                guard let candidate = JournalCandidates.candidate(for: stream) else { continue }
                content = queueContents(for: [candidate])[0]
            }
            if i == index { start = contents.count }
            contents.append(content)
        }
        guard !contents.isEmpty else { return }
        listening.cancel()
        leaveRadio()
        let player = self.player
        Task { await player.play(contents, startAt: start) }
    }

    // MARK: - Поиск в «Моё»

    /// FTS5 по библиотеке вне главного потока. Сбой чтения — честная ошибка вызывающему.
    func searchLibrary(_ query: String) async throws -> LibraryMatches {
        let store = self.store
        return try await Task.detached(priority: .userInitiated) { try store.search(query) }.value
    }
}
