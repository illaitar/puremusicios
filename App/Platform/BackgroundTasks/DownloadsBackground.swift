import BackgroundTasks
import Core
import Synchronization
import UIKit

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
