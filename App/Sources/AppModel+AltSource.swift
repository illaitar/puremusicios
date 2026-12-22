import Foundation
import Library
import Player
import Presentation
import Sourcing

/// «Скачать из другого источника…» (решение пользователя 2026-12-08: заменить цензурную версию из Яндекса):
/// поиск того же трека у всех включённых источников, прослушка отрывка, «Скачать этот» — замена звука трека.
extension AppModel {
    /// Поиск листа: те же источники и настройки, что у единого поиска; Bandcamp (только ссылки) не спрашивается.
    var altSearch: AltSourceSearch {
        AltSourceSearch(sources: sources.offerSources, preferences: sources.preferences)
    }

    /// Модель листа для трека библиотеки или ожидающей строки.
    func altSourceModel(for subject: AltSubject) -> AltSourceModel {
        let search = altSearch
        let store = self.store
        let lists = self.lists
        return AltSourceModel(
            subject: subject, board: board,
            search: { query, target in try await search.search(query, target: target) },
            existing: { candidate in
                try? store.trackID(provider: candidate.provider, providerID: candidate.providerID)
            },
            stopPending: { lists.stopSaving($0) },
            settle: { pending, trackID in
                do {
                    try store.settlePending(provider: pending.provider, providerID: pending.providerID, into: trackID)
                    return nil
                } catch {
                    return ErrorText.describe(error, failed: "Скачалось, но лайк и плейлисты не перенеслись")
                }
            })
    }

    /// Звук трека заменён (`DownloadQueue.replace` → `LibraryStore.audioSwaps`), старый файл ещё на диске: плеер
    /// переходит на новый — играющий с той же секунды (длительности разошлись больше чем на 2 с — с 0:00), игра и
    /// пауза как были; места очереди и сессия — на новом файле, следующие в движке собираются заново; предзагрузка
    /// забывает прежний ключ источника (его байты — старая версия). Старый файл удаляется, когда это вернулось.
    func connectAudioSwaps() {
        let player = self.player
        let prefetch = self.prefetch
        store.audioSwaps.connect { replaced in
            await prefetch.forget([replaced.oldSourceKey])
            await player.replaceAudio(with: replaced.track, previousDurationMs: replaced.oldDurationMs)
        }
    }

    /// Прослушка отрывка для листа: поток своим путём источника строки, плеер библиотеки на паузе, пока звучит.
    func altPreview() -> AltPreviewPlayer {
        let search = altSearch
        return AltPreviewPlayer(player: player, resolve: { try await search.previewStream($0) })
    }
}
