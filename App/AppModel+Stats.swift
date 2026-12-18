import Foundation
import Core
import Library
import Player
import Presentation
import UIKit

/// «Итоги» (план 21): сбор того, что видит только приложение, — откуда начато (книга контекстов по местам очереди и
/// потокам прослушки), выход звука, начатые поиски (без текста), откуда сохранено. Всё локально; запись — очередь
/// журнала вне главного потока (`ListeningJournal.record`).
extension AppModel {
    /// Слежение за очередью, прослушкой, поиском и сохранениями. После `connectRecognition`: его `onSaved` остаётся
    /// первым в цепочке.
    func connectStats() {
        let stats = self.stats
        let journal = self.journal
        stats.record = { journal.record($0) }
        let store = self.store
        stats.load = { try store.statsJournal() }       // «Итоги» читают журнал вне главного потока
        // Места очереди и поток прослушки — в книгу при первом появлении, с экраном в этот момент.
        let player = self.player
        Task { [weak self] in
            for await slots in Observations({ player.queue.map(\.slot.uuidString) }) {
                guard let self else { return }
                let fresh = slots.filter { !stats.contexts.knows($0) }
                guard !fresh.isEmpty else { continue }
                stats.contexts.note(fresh, context: self.screenPlayContext)
            }
        }
        let listening = self.listening
        Task { [weak self] in
            for await id in Observations({ listening.pending?.id }) {
                guard let self else { return }
                guard let id else { continue }
                stats.contexts.note([id], context: self.screenPlayContext, overwrite: true)   // новое «слушать»
            }
        }
        // Поиск: начатый ввод; текст не пишется.
        let search = self.search
        Task {
            for await query in Observations({ search.query }) {
                stats.queryChanged(query)
            }
        }
        // Сохранение: откуда — экран, когда строка встала; событие — когда трек в библиотеке.
        let board = self.board
        Task { [weak self] in
            for await ids in Observations({ board.active.map(\.id) }) {
                guard let self else { return }
                stats.saveRequested(ids, origin: self.screenPlayContext)
            }
        }
        let previous = board.onSaved
        board.onSaved = { candidate, trackID in
            previous?(candidate, trackID)
            stats.saved(candidate.id)
        }
        // Карточка Главной: «Недавнее» сменилось (новое прослушивание, и при запуске) — журнал перечитать,
        // но только пока приложение на экране (в фоне не гоняем полный скан `plays` после каждой песни).
        @MainActor final class HomeStatsGate {
            var stale = false
        }
        let gate = HomeStatsGate()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { _ in
            MainActor.assumeIsolated {
                guard gate.stale else { return }
                gate.stale = false
                Task { await stats.updateHome() }
            }
        }
        Task { [weak self] in
            var seen: String??
            for await last in Observations({ [weak self] in self?.recentPlays.first?.lastPlayedAt }) {
                guard last != seen else { continue }
                seen = last
                if UIApplication.shared.applicationState == .active {
                    gate.stale = false
                    await stats.updateHome()
                } else {
                    gate.stale = true
                }
            }
        }
    }

    /// Контекст прослушивания в начале: метки радио (волна или станция), трек-миксап, иначе — что записала книга.
    func statsContext(entry: QueueEntry?, instance: String) -> PlayContext? {
        PlayContextRules.playContext(noted: stats.contexts.context(for: instance), radio: isRadio(entry),
                                     wave: isWaveOn, mashup: entry?.track?.provider == .mashup)
    }

    /// Выход звука сейчас: тип порта и привязка эквалайзера «это машина».
    var listeningRoute: ListeningRoute {
        PlayContextRules.route(portType: eq.output.portType, isCar: eq.output.kind == .car || eq.binding?.kind == .car)
    }

    /// Экран сейчас глазами статистики: вкладка, страница сверху её стека, «Сейчас играет», перемешивание.
    private var screenPlayContext: PlayContext? {
        let tab: PlayContextRules.Tab
        let top: Route?
        switch navigation.tab {
        case .home: (tab, top) = (.home, nil)
        case .search: (tab, top) = (.search, navigation.searchPath.last)
        case .mine: (tab, top) = (.mine, navigation.minePath.last)
        case .settings: (tab, top) = (.other, nil)
        }
        let queue = player.queue.map { $0.track?.id ?? "stream:\($0.slot)" }
        let shuffled = player.isShuffled || PlayContextRules.isShuffledLibrary(queue: queue, library: tracks.map(\.id))
        return PlayContextRules.screenContext(tab: tab, page: top.flatMap(Self.statsPage), nowPlaying: navigation.showsNowPlaying,
                                              shuffled: shuffled)
    }

    private static func statsPage(_ route: Route) -> PlayContextRules.Page? {
        switch route.screen {
        case .album, .libraryAlbum: .album
        case .artist: .artist
        case .playlist: .playlist
        case .mine(let row):
            switch row {
            case .liked: .liked
            case .playlists: .playlist
            case .artists, .albums, .tracks: .library
            }
        }
    }
}
