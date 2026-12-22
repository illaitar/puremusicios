import Analysis
import AnalysisStore
import Foundation
import Library
import Player
import Presentation
import Settings
import Sourcing

/// «Плейлист дня» (план 22). Подбор и хранение — `DailyPlaylist`; здесь — сборка (сеть YouTube Music, ключи с
/// псевдонимами, дуга энергии по анализам из базы) и «Слушать»; новое дня заранее качает предзагрузка
/// (AppModel+Prefetch). В `AppModel.swift` только свойство `daily` и вызов `connectDaily()`.
extension AppModel {
    /// Сеть — тот же YouTubeSource (волна трека, страница альбома, тот же трек на YouTube Music); YouTube Music выключен
    /// в «Источниках» — без сети. Порядок — дуга энергии (`EnergyArc`) по анализам треков из базы.
    static func makeDaily(store: LibraryStore, source: YouTubeSource, sources: SourceStack) -> DailyPlaylist {
        let preferences = sources.preferences
        let aliases = sources.aliases
        return DailyPlaylist(
            store: store,
            sources: .live(source: source, youtubeEnabled: { preferences.current.isEnabled(.youtube) }),
            arrange: { items in await arrangeDaily(items, store: store) },
            libraryKeys: { keys in aliases.expand(keys) })
    }

    /// Дуга энергии: признаки треков библиотеки — из `track_analysis` (вне главного потока); без анализа и новое —
    /// на местах чередования.
    static func arrangeDaily(_ items: [DailyItem], store: LibraryStore) async -> [DailyItem] {
        let tracks = items.compactMap { item -> LibraryTrack? in
            if case .track(let track) = item.content { track } else { nil }
        }
        let traits = await Task.detached(priority: .userInitiated) { () -> [String: TransitionTraits] in
            var found: [String: TransitionTraits] = [:]
            for track in tracks {
                guard let record = try? store.currentAnalysis(trackID: track.id),
                      let analysis = try? TrackAnalysis(record: record),
                      let traits = TransitionTraits(analysis, gainDB: track.gainDB) else { continue }
                found[track.id] = traits
            }
            return found
        }.value
        return EnergyArc.arrange(items) { item in
            if case .track(let track) = item.content { traits[track.id] } else { nil }
        }
    }

    /// Сегодняшний — при запуске (собрать или прочитать). Новое дня заранее качает предзагрузка (AppModel+Prefetch:
    /// полоса Главной, а открытый экран дня — вперёд всех).
    func connectDaily() {
        let daily = self.daily
        Task { await daily.ensureToday() }
    }

    /// «Слушать» (с первого или с этой строки) и «Перемешать»: очередь — весь день; новое — потоком (уже скачанное —
    /// файлом), контекст журнала — «Плейлист дня».
    func playDaily(startAt index: Int = 0, shuffled: Bool = false) {
        guard let today = daily.today, today.items.indices.contains(index) else { return }
        let contents = queueContents(for: today.items)
        listening.cancel()
        leaveRadio()
        let player = self.player
        let stats = self.stats
        player.setShuffle(shuffled)
        let start = shuffled ? Int.random(in: contents.indices) : index
        Task {
            let slots = await player.play(contents, startAt: start)
            stats.contexts.note(slots.map(\.uuidString), context: .daily, overwrite: true)
        }
    }

    /// Строки дня → элементы очереди: трек — файлом; новое — как строка радио (`queueContents(for:)`).
    func queueContents(for items: [DailyItem]) -> [QueueEntry.Content] {
        items.map { item in
            switch item.content {
            case .track(let track): .track(track)
            case .stream(let candidate): queueContents(for: [candidate])[0]
            }
        }
    }

    /// «Сохранить как плейлист»: тост с именем; сбой — причина в `lists.actionError` (тост списков).
    func saveDailyAsPlaylist() async {
        guard let today = daily.today else { return }
        guard await daily.saveAsPlaylist(lists) != nil else { return }
        notice.show("Сохранено: «\(DailyPlan.playlistName(day: today.day))»")
    }
}
