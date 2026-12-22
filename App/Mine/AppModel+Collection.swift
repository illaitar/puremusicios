import Foundation
import Library
import Player
import Presentation
import Sourcing

/// «Моё» по образцу «Коллекции»: «Моя волна по коллекции» — только своё, без сети; строки «Мне нравится» и топа года
/// играют своим списком, журнал «Итогов» знает, откуда начато.
extension AppModel {
    /// Играет (или на паузе) «Моя волна по коллекции»: текущее место очереди поставлено ею.
    var isCollectionWaveOn: Bool {
        guard let slot = player.currentEntry?.slot else { return false }
        return collectionWaveSlots.contains(slot)
    }

    /// Есть из чего: хотя бы один скачанный музыкальный трек.
    var canStartCollectionWave: Bool { !tracks.isEmpty }

    /// «Моя волна по коллекции»: скачанные треки библиотеки — лайкнутые через один с остальными, перемешано
    /// (`CollectionWave`), дальше порядок по тональности и темпу, если «Сводить по битам» включено. Сети нет: всё —
    /// файлами. Перемешивание плеера выключается, иначе оно смешало бы лайки обратно.
    func startCollectionWave() {
        let liked = lists.shelf.liked.compactMap(\.savedTrack)
        let order = CollectionWave.order(liked: liked, library: tracks)
        guard !order.isEmpty else { return }
        let contents = arrangeRadio(order.map { QueueEntry.Content.track($0) }, after: nil)
        listening.cancel()
        leaveRadio()
        let player = self.player
        let stats = self.stats
        player.setShuffle(false)
        Task {
            let slots = await player.play(contents, startAt: 0)
            collectionWaveSlots = Set(slots)
            stats.contexts.note(slots.map(\.uuidString), context: .wave, overwrite: true)
        }
    }

    /// Строка «Мне нравится» на корне «Моё»: скачанные лайки с неё, контекст журнала — «Мне нравится».
    func playLiked(_ saved: [LibraryTrack], startAt index: Int) {
        guard saved.indices.contains(index) else { return }
        listening.cancel()
        leaveRadio()
        let player = self.player
        let stats = self.stats
        Task {
            let slots = await player.play(saved.map { QueueEntry.Content.track($0) }, startAt: index)
            stats.contexts.note(slots.map(\.uuidString), context: .liked, overwrite: true)
        }
    }

    /// Топ года строками: треки — файлами, остальное — потоком (как «Недавнее»), с этой строки.
    func playTop(_ items: [CollectionTopItem], startAt index: Int) {
        guard items.indices.contains(index) else { return }
        let contents = items.map { item -> QueueEntry.Content in
            switch item {
            case .track(let track, _): .track(track)
            case .stream(let candidate, _): queueContents(for: [candidate])[0]
            }
        }
        listening.cancel()
        leaveRadio()
        let player = self.player
        Task { await player.play(contents, startAt: index) }
    }

    /// Топ треков года строками для «Мой <год>».
    func topItems(_ ranks: [StatsRank]) -> [CollectionTopItem] {
        CollectionTopItem.items(ranks, tracks: tracks) { [self] in libraryKey(for: $0) }
    }
}
