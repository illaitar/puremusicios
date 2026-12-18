import Core
import Foundation
import Library
import Presentation

/// Запуск: библиотека ещё открывается, открылась или нет. Ошибку показываем, а не прячем.
enum AppBoot {
    case starting
    case ready(AppModel)
    case failed(String)

    /// Открыть базу (миграции) и подмести хвосты прошлых сохранений — вне главного потока: первый кадр их не ждёт.
    @MainActor static func start() async -> AppBoot {
        do {
            let (paths, store, restored) = try await Task.detached(priority: .userInitiated) {
                let paths = StoragePaths.app()
                // План 07: отложенное восстановление снимка, уборка, недельный снимок (AppModel+Storage).
                let (store, restored) = try AppBoot.openLibrary(paths: paths)
                return (paths, store, restored)
            }.value
            #if DEBUG
                await DemoLibrary.seedIfRequested(store: store)  // `-NDemoLibrary YES`: демо-треки для скриншотов
            #endif
            return .ready(AppModel(paths: paths, store: store, restored: restored))
        } catch {
            return .failed(ErrorText.describe(error, failed: "Не открылась библиотека"))
        }
    }
}

extension AppBoot {
    /// План 07: до открытия базы — отложенное восстановление; после восстановления уборка сирот не трогает (в снимке
    /// нет треков новее него); недельный снимок, если пора. Вызывать вне главного потока.
    nonisolated static func openLibrary(paths: StoragePaths) throws -> (
        LibraryStore, RestoreOutcome
    ) {
        let restored = SnapshotStore.applyPendingRestore(paths: paths)
        let store = try LibraryStore(paths: paths)
        var afterRestore = false
        if case .restored = restored {
            afterRestore = true
            // Файлы треков новее снимка — в Documents/Recovered: следующая уборка стёрла бы их как сирот.
            do {
                let moved = try SnapshotStore.setAsideUnreferencedMusic(store: store)
                DebugLog.append("restore set-aside files=\(moved)", paths: paths)
            } catch {
                DebugLog.append(
                    "restore set-aside error=\(String(reflecting: error))", paths: paths)
            }
        }
        // До любой упаковки: недописанные версии, сироты, старый staging (§4.1, Example D).
        try StartupSweep.run(store: store, removeOrphans: !afterRestore)
        return (store, restored)
    }

    /// Запуск один на процесс: экран и фоновая задача перепаковки ждут одну и ту же библиотеку.
    @MainActor static func startOnce() async -> AppBoot {
        if let running = BootOnce.task { return await running.value }
        let task = Task { @MainActor () -> AppBoot in
            let boot = await AppBoot.start()
            // Итог восстановления снимка — тостом (и строкой в «Резервных копиях»).
            if case .ready(let model) = boot, let text = model.storage.launchRestoreText {
                model.notice.show(text)
            }
            return boot
        }
        BootOnce.task = task
        return await task.value
    }
}

@MainActor private enum BootOnce {
    static var task: Task<AppBoot, Never>?
}
