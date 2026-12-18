import BackgroundTasks
import Repacker

/// Перепаковка в фоне: `BGProcessingTask` «plastinka.repack» (Info.plist `BGTaskSchedulerPermittedIdentifiers`,
/// `UIBackgroundModes` += processing). Ставится, пока у прогона есть остаток (не после «Остановить»); система сама
/// решает когда — может отложить надолго.
enum RepackBackground {
    static let identifier = "plastinka.repack"

    /// Из `PlastinkaApp.init` — до конца запуска приложения.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            let job = UncheckedTask(task: task)
            Task { @MainActor in await run(job) }
        }
    }

    @MainActor static func run(_ job: UncheckedTask) async {
        guard case .ready(let model) = await AppBoot.startOnce() else {
            job.task.setTaskCompleted(success: false)
            return
        }
        let board = model.storage.repack
        job.task.expirationHandler = { Task { @MainActor in board.cancel(byUser: false) } }
        let report: RepackRunner.Report?
        if board.isRunning {
            report = await board.wait()
        } else if !board.stoppedByUser, let task = board.resume() {
            report = await task.value
        } else {
            report = nil
        }
        job.task.setTaskCompleted(
            success: report.map { !$0.cancelled && $0.stopReason == nil } ?? true)
    }

    /// Остаток есть — попросить систему о фоновом времени; нет (или пользователь остановил) — снять просьбу.
    @MainActor static func schedule(_ wanted: Bool) {
        guard wanted else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Симулятор и отключённое «Обновление контента» не дают фон — перепаковка идёт, пока приложение открыто.
            print("BGTaskScheduler: \(error)")
        }
    }
}
