import BackgroundTasks
import Core
import Foundation
import Library
import Presentation
import Sourcing
import Synchronization
import UIKit

/// План 05b: загрузки очереди докачиваются в фоне. Сборка и подключение здесь; в `AppModel.swift` — одно свойство
/// и два вызова. Байты качает системная фоновая сессия (`BackgroundURLSession`), готовые куски ложатся в общее
/// хранилище; упаковка — когда приложению дают время (пробуждение событиями сессии, `BGProcessingTask`
/// «plastinka.downloads», следующее открытие).
extension AppModel {
    /// Создаётся ПОСЛЕ очереди загрузок: итог доски — спискам, очереди, потом фону (снять закрепление).
    /// Обновление ссылки после 403/410 — заново, мимо кэша ссылок. Фоновая передача использует быстрый путь.
    static func makeBackgroundDownloads(store: LibraryStore, board: SaveBoard, jobs: DownloadJobs, bytes: ByteStore,
                                        source: YouTubeSource) -> BackgroundHandoff {
        let session = DownloadsBackground.session
        let fetcher = BackgroundFetcher(store: bytes, transport: session, refresh: { _, key in
            source.forgetStream(providerID: key.videoID)
            guard let fresh = try await source.backgroundBytes(providerID: key.videoID) else { throw ByteFetchError.noLink }
            return fresh
        })
        let handoff = BackgroundHandoff(store: store, board: board, jobs: jobs, fetcher: fetcher,
                                        live: { bytes.live(videoID: $0) },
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
        _ = center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await handoff.handOff(resolve: false) }
        }
        _ = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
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
}

/// Фоновые загрузки на уровне приложения: сессия (одна на процесс), completion handler её событий,
/// `BGProcessingTask` «plastinka.downloads» (Info.plist `BGTaskSchedulerPermittedIdentifiers`).
enum DownloadsBackground {
    static let identifier = "plastinka.downloads"
    /// Сессия с тем же именем подхватывает задачи прошлых запусков: создаётся с моделью, до событий.
    static let session = BackgroundURLSession()
    /// Системный completion handler событий сессии (`handleEventsForBackgroundURLSession`).
    @MainActor static var eventsCompletion: (() -> Void)?

    @MainActor static func finishEvents() {
        let completion = eventsCompletion
        eventsCompletion = nil
        completion?()
    }

    /// Из `PlastinkaApp.init` — до конца запуска приложения.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            let job = UncheckedTask(task: task)
            Task { @MainActor in await run(job) }
        }
    }

    /// Система дала время с сетью: насос очереди до её конца или срока; в срок — идущие в фоновую сессию (живые
    /// ссылки, мгновенно: после срока система ждёт `setTaskCompleted` недолго), иначе — и ближайшие.
    @MainActor static func run(_ job: UncheckedTask) async {
        guard case .ready(let model) = await AppBoot.startOnce() else {
            job.task.setTaskCompleted(success: false)
            return
        }
        let jobs = model.downloadJobs
        let handoff = model.backgroundDownloads
        let expired = ExpiryFlag()
        job.task.expirationHandler = { expired.set() }
        await jobs.pump()
        var tick = 0
        while !expired.isSet, jobs.counts.left > 0, !jobs.paused {
            try? await Task.sleep(for: .seconds(1))
            tick += 1
            if tick % 5 == 0 { await jobs.refresh() }
        }
        await handoff.handOff(resolve: !expired.isSet)
        let left = jobs.counts.left > 0 && !jobs.paused
        schedule(left)
        job.task.setTaskCompleted(success: !left)
    }

    /// Очередь не пуста — попросить систему о фоновом времени с сетью; пуста или на паузе — снять просьбу.
    @MainActor static func schedule(_ wanted: Bool) {
        guard wanted else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Симулятор и выключенное «Обновление контента» не дают фон — докачает сессия и следующее открытие.
            print("BGTaskScheduler: \(error)")
        }
    }

    /// Отсрочка системы на время работы (≈ 30 с): кончилась раньше — работа обрывается вместе с приложением.
    @MainActor static func withGrace(_ name: String, _ work: @MainActor () async -> Void) async {
        let grace = Grace()
        grace.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { grace.end() }
        }
        await work()
        grace.end()
    }

    /// Отсрочка: вернуть её системе один раз — по концу работы или по сроку.
    @MainActor final class Grace {
        var id = UIBackgroundTaskIdentifier.invalid

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}

/// Срок BGProcessingTask вышел (системный `expirationHandler`, любой поток).
final class ExpiryFlag: Sendable {
    private let flag = Atomic<Bool>(false)
    func set() { flag.store(true, ordering: .relaxed) }
    var isSet: Bool { flag.load(ordering: .relaxed) }
}

/// Делегат приложения: система будит его событиями фоновой сессии — запомнить completion handler и поднять
/// модель (она создаёт сессию с тем же именем, и события доставляются).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundFetcher.identifier else {
            completionHandler()
            return
        }
        DownloadsBackground.eventsCompletion = completionHandler
        Task { _ = await AppBoot.startOnce() }
    }
}
