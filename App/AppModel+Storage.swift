import BackgroundTasks
import Core
import Foundation
import Library
import Observation
import Player
import Repacker
import Settings

/// План 07: «Качество и память» и «Резервные копии» — перепаковка (`RepackBoard`), снимки базы, итог восстановления
/// при запуске. Отдельно от `AppModel`, чтобы там была одна строка.
@MainActor @Observable
final class StorageModel {
    let paths: StoragePaths
    let store: LibraryStore
    let repack: RepackBoard
    /// Итог отложенного восстановления на этом запуске (`AppBoot.openLibrary`).
    let launchRestore: RestoreOutcome
    /// Снимки, новые сверху; nil — ещё не читали.
    private(set) var snapshots: [SnapshotInfo]?
    /// Восстановление ждёт перезапуска.
    private(set) var pendingRestore = false
    /// Итог «Сделать копию сейчас» / «Восстановить» или причина сбоя.
    private(set) var backupMessage: String?
    private(set) var isSnapshotting = false

    init(paths: StoragePaths, store: LibraryStore, player: PlayerEngine, settings: SettingsStore,
         restored: RestoreOutcome) {
        self.paths = paths
        self.store = store
        self.launchRestore = restored
        // Очередь плеера защищена: её треки перепаковываются последними и только если ушли из очереди (решение 4).
        let runner = RepackRunner(store: store, protectedTrackIDs: { [weak player] in
            await MainActor.run { Set(player?.queue.map(\.id) ?? []) }
        })
        repack = RepackBoard(store: store, runner: runner, budgetBytes: { settings[.spaceBudgetGB] > 0
            ? Int64(settings[.spaceBudgetGB]) * 1_000_000_000 : 0 })
        repack.onWorkLeft = { left, byUser in RepackBackground.schedule(left && !byUser) }
        pendingRestore = SnapshotStore.pendingRestore(paths: paths) != nil
        // Еженедельный снимок — в фоне после запуска, не блокируя первый кадр.
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(12))
            do {
                try SnapshotStore.takeWeeklyIfDue(store: store)
            } catch {
                DebugLog.append("snapshot weekly error=\(String(reflecting: error))", paths: paths)
            }
        }
    }

    /// Строка итога восстановления для тоста и «Резервных копий»; nil — восстановления не было.
    var launchRestoreText: String? {
        switch launchRestore {
        case .none: nil
        case .restored(let date):
            date.map { "База восстановлена из копии от \($0.formatted(.dateTime.day().month(.wide).hour().minute()))" }
                ?? "База восстановлена из копии"
        case .failed(let reason): "Восстановление не вышло: \(reason)"
        }
    }

    func refreshSnapshots() async {
        let paths = self.paths
        snapshots = await Task.detached(priority: .userInitiated) { SnapshotStore.list(paths: paths) }.value
        pendingRestore = SnapshotStore.pendingRestore(paths: paths) != nil
    }

    /// «Сделать копию сейчас».
    func snapshotNow() async {
        guard !isSnapshotting else { return }
        isSnapshotting = true
        defer { isSnapshotting = false }
        let store = self.store
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try SnapshotStore.snapshot(of: store, kind: .manual)
            }.value
            backupMessage = "Копия сделана"
        } catch {
            backupMessage = "Копия не сделана: \(error.localizedDescription)"
        }
        await refreshSnapshots()
    }

    /// Числа для подтверждения: треков в копии, сейчас, файлов, которых не окажется.
    func restoreFacts(_ info: SnapshotInfo) async -> (inCopy: Int?, now: Int?, missing: Int?) {
        let (store, paths) = (self.store, self.paths)
        return await Task.detached(priority: .userInitiated) {
            (info.trackCount, try? store.allTracks().count, SnapshotStore.missingFileCount(in: info, paths: paths))
        }.value
    }

    func stageRestore(_ info: SnapshotInfo) {
        do {
            try SnapshotStore.stageRestore(of: info, paths: paths)
            pendingRestore = true
            backupMessage = "Закройте приложение (смахните вверх) и откройте снова — база вернётся к копии"
        } catch {
            backupMessage = "Не удалось подготовить восстановление: \(error.localizedDescription)"
        }
    }

    func cancelRestore() {
        SnapshotStore.cancelPendingRestore(paths: paths)
        pendingRestore = false
        backupMessage = "Восстановление отменено"
    }
}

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
        job.task.setTaskCompleted(success: report.map { !$0.cancelled && $0.stopReason == nil } ?? true)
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

/// `BGTask` не Sendable: передаётся на главный актор один раз, дальше трогается только там и в системном
/// `expirationHandler`.
struct UncheckedTask: @unchecked Sendable {
    let task: BGTask
}
