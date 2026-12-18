import Core
import Library
import Observation
import Presentation
import Sourcing
import UIKit

extension AppModel {
    /// Создаётся ПОСЛЕ очереди загрузок: итог доски — спискам, очереди, потом фону (снять закрепление).
    /// Обновление ссылки после 403/410 — заново, мимо кэша ссылок. Фоновая передача использует быстрый путь.
    static func makeBackgroundDownloads(
        store: LibraryStore, board: SaveBoard, jobs: DownloadJobs, bytes: ByteStore,
        source: YouTubeSource, preferences: SourcePreferencesBox
    ) -> BackgroundHandoff {
        let session = DownloadsBackground.session
        let fetcher = BackgroundFetcher(
            store: bytes, transport: session,
            refresh: { _, key in
                source.forgetStream(providerID: key.videoID)
                guard let fresh = try await source.backgroundBytes(providerID: key.videoID) else {
                    throw ByteFetchError.noLink
                }
                return fresh
            })
        let handoff = BackgroundHandoff(
            store: store, board: board, jobs: jobs, fetcher: fetcher,
            live: { bytes.live(videoID: $0) },
            allowsLookahead: {
                let settings = preferences.current
                guard settings.isActive(.youtube) else { return false }
                guard let order = settings.priorityOrder else { return true }
                return order.first(where: settings.isActive) == .youtube
            },
            resolve: { candidate in
                try await source.backgroundBytes(providerID: candidate.providerID)
            })
        // Сессия — после того, как итоги кусков есть кому показать и упаковать: события прошлого запуска приходят сразу.
        session.attach(fetcher)
        return handoff
    }

    /// Запуск: куски прошлого раза — снова «в фоне». На переднем плане ссылки ближайших задач держатся живыми
    /// (`warmLinks`, при каждом сдвиге очереди). Приложение уходит с экрана — сначала мгновенная отдача по живым
    /// ссылкам (пока оно не в фоне: такие задачи система не откладывает), в фоне — resolve остальных и просьба
    /// о `BGProcessingTask`. Система разбудила событиями сессии — итоги кусков доводятся, следующие треки в фон,
    /// потом её completion handler.
    func connectBackgroundDownloads() {
        let handoff = backgroundDownloads
        let jobs = downloadJobs
        Task { await handoff.restore() }
        Task {
            for await _ in Observations({ jobs.counts }) {
                guard UIApplication.shared.applicationState == .active else { continue }
                await handoff.warmLinks()
            }
        }
        let center = NotificationCenter.default
        _ = center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in await handoff.handOff(resolve: false) }
        }
        _ = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                await DownloadsBackground.withGrace("Загрузки в фон") { await handoff.handOff() }
                DownloadsBackground.schedule(jobs.counts.left > 0 && !jobs.paused)
            }
        }
        DownloadsBackground.session.onEventsFinished {
            Task { @MainActor in
                await DownloadsBackground.withGrace("Загрузки в фон") {
                    await handoff.settle()
                    await handoff.handOff()
                }
                DownloadsBackground.finishEvents()
            }
        }
    }

    func save(_ candidate: Candidate) {
        board.save(candidate)
    }

    /// Скачан ли трек: уже в библиотеке или только что сохранён (библиотека догонит). Одно правило для всех экранов.
    func isSaved(_ candidate: Candidate) -> Bool {
        board.isSaved(candidate)
    }

    /// План 05 (в плане 19): идут сохранения — отсрочка в фоне; кончились — вернуть её системе.
    func connectBackgroundGrace() {
        let board = self.board
        let grace = BackgroundGrace()
        Task {
            for await busy in Observations({ !board.active.isEmpty }) { grace.update(busy: busy) }
        }
    }
}
