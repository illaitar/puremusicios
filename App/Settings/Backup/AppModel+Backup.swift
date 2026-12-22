import Core
import Equalizer
import Foundation
import Library
import Mashup
import Observation
import Presentation
import Settings
import Synchronization

extension AppModel {
    /// Раздел копии: стили миксапов (план 24, файлы `MashupStyles/<id>.json`).
    static let mashupStylesSection = "mashupStyles"
    /// Раздел копии: строки других источников, ведущие к трекам библиотеки (`SourceAliases`, ✓ в поиске).
    static let sourceAliasesSection = "sourceAliases"

    private var exportDirectory: URL {
        paths.caches.appending(path: "Export", directoryHint: .isDirectory)
    }
    private var importDirectory: URL {
        paths.caches.appending(path: "Import", directoryHint: .isDirectory)
    }

    // MARK: - Экспорт

    /// Размеры уровней и свободное место — до выбора.
    func estimateBackup() async {
        let store = self.store
        let paths = self.paths
        do {
            let (estimate, free) = try await Task.detached(priority: .userInitiated) {
                let free = try? paths.documents.resourceValues(forKeys: [
                    .volumeAvailableCapacityForImportantUsageKey
                ])
                .volumeAvailableCapacityForImportantUsage
                return (try LibraryExporter.estimate(store: store), free)
            }.value
            backup.estimate = estimate
            backup.freeBytes = free
            backup.estimateError = nil
        } catch {
            backup.estimateError = BackupModel.describe(error, failed: "Размер копии не посчитался")
        }
    }

    /// «Сделать копию»: папка `Plastinka-ГГГГ-ММ-ДД` во временной папке; дальше — «Сохранить в Файлы» или архив.
    func exportLibrary(level: BackupLevel) {
        guard !backup.isBusy else { return }
        let settingsValue: BackupValue
        let equalizerValue: BackupValue
        let sections: [String: BackupValue]
        do {
            settingsValue = try BackupValue(jsonData: settings.exportBackup())
            eq.flush()
            equalizerValue = try BackupValue(jsonData: EQStore.encodeBackup(eq.document))
            sections = try backupSections()
        } catch {
            backup.export = .failed(BackupModel.describe(error, failed: "Копия не сделана"))
            return
        }
        let (store, directory, model) = (self.store, exportDirectory, backup)
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        let cancel = BackupCancel()
        model.cancel = cancel
        model.export = .running(BackupProgress())
        model.zip = .none
        model.exportMessage = nil
        model.task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                () -> Result<(URL, Int64), Error> in
                Result {
                    // Прежняя подготовленная копия (и её архив) — прочь: место телефона.
                    try? FileManager.default.removeItem(at: directory)
                    let folder = try LibraryExporter.export(
                        store: store, level: level, into: directory, appVersion: version,
                        appBuild: build,
                        settings: settingsValue, equalizer: equalizerValue, sections: sections,
                        isCancelled: { cancel.isCancelled },
                        progress: { progress in
                            Task { @MainActor in model.exportProgress(progress) }
                        })
                    return (folder, Self.folderSize(folder))
                }
            }.value
            model.task = nil
            switch result {
            case .success(let (folder, bytes)):
                model.export = .done(folder: folder, bytes: bytes)
            case .failure(let error):
                model.export =
                    error as? BackupError == .cancelled
                    ? .idle : .failed(BackupModel.describe(error, failed: "Копия не сделана"))
            }
        }
    }

    /// «Поделиться архивом»: системный zip папки (`NSFileCoordinator.forUploading`) рядом с ней.
    func zipExport() {
        guard case .done(let folder, _) = backup.export, !backup.isBusy else { return }
        if case .making = backup.zip { return }
        let model = backup
        let target = folder.deletingLastPathComponent().appending(
            path: folder.lastPathComponent + ".zip")
        model.zip = .making
        model.task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                () -> Result<Int64, Error> in
                Result {
                    try BackupZip.zip(folder: folder, to: target)
                    let attributes = try FileManager.default.attributesOfItem(
                        atPath: target.path(percentEncoded: false))
                    return (attributes[.size] as? NSNumber)?.int64Value ?? 0
                }
            }.value
            model.task = nil
            switch result {
            case .success(let bytes): model.zip = .ready(target, bytes: bytes)
            case .failure(let error):
                model.zip = .failed(BackupModel.describe(error, failed: "Архив не собрался"))
            }
        }
    }

    /// Итог «Сохранить в Файлы»: папка переехала — подготовленной копии больше нет.
    func exportMoved(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            backup.exportMessage = "Сохранено в «Файлы»: \(url.lastPathComponent)"
            discardExport()
        case .failure(let error):
            backup.exportMessage = BackupModel.describe(error, failed: "В «Файлы» не сохранилось")
        }
    }

    /// Убрать подготовленную копию и архив из временной папки.
    func discardExport() {
        guard !backup.isBusy else { return }
        try? FileManager.default.removeItem(at: exportDirectory)
        backup.export = .idle
        backup.zip = .none
    }

    func cancelBackupWork() {
        backup.cancel.cancel()
    }

    /// Разделы вне базы: стили миксапов и строки других источников, ведущие к трекам библиотеки.
    private func backupSections() throws -> [String: BackupValue] {
        var sections: [String: BackupValue] = [:]
        let styleStore = mashups.styleStore
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: styleStore.directory, includingPropertiesForKeys: nil))
            ?? []
        var styles: [String: BackupValue] = [:]
        for file in files where file.pathExtension == "json" {
            let projectID = file.deletingPathExtension().lastPathComponent
            let value = styleStore.styles(projectID: projectID)
            guard !value.isEmpty else { continue }
            styles[projectID] = try BackupValue(jsonData: JSONEncoder().encode(value))
        }
        if !styles.isEmpty { sections[Self.mashupStylesSection] = .object(styles) }
        var aliases: [String: BackupValue] = [:]
        for key in Set(libraryTracks.map(\.sourceKey)) {
            for anchor in sources.aliases.anchors(of: key) { aliases[anchor] = .string(key) }
        }
        if !aliases.isEmpty { sections[Self.sourceAliasesSection] = .object(aliases) }
        return sections
    }

    nonisolated private static func folderSize(_ folder: URL) -> Int64 {
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys))
        while let url = enumerator?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true
            else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    // MARK: - Импорт

    /// Выбранное в «Файлах»: `library.json`, папка копии или `.zip` (распаковывается во временную папку).
    func openBackup(_ url: URL) {
        guard !backup.isBusy else { return }
        closeImport()
        let model = backup
        if url.startAccessingSecurityScopedResource() { model.scopedURL = url }
        let scratch = importDirectory.appending(
            path: UUID().uuidString, directoryHint: .isDirectory)
        model.scratch = scratch
        model.importState = .opening
        model.task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try BackupPackage.open(url, scratch: scratch) }
            }.value
            model.task = nil
            switch result {
            case .success(let package):
                await previewBackup(package)
            case .failure(let error):
                model.importState = .failed(
                    BackupModel.describe(error, failed: "Копия не открылась"))
                closeImportAccess()
            }
        }
    }

    /// «Объединить» ↔ «Заменить всё»: предпросмотр пересчитывается.
    func setImportMode(_ mode: ImportMode) {
        guard backup.mode != mode else { return }
        backup.mode = mode
        guard case .preview(let preview) = backup.importState, !backup.isBusy else { return }
        backup.task = Task {
            await previewBackup(preview.package)
            backup.task = nil
        }
    }

    /// Предпросмотр — тот же проход импорта в транзакции с откатом; настройки и эквалайзер — их разница.
    private func previewBackup(_ package: BackupPackage) async {
        let (store, mode, model) = (self.store, backup.mode, backup)
        let result = await Task.detached(priority: .userInitiated) {
            Result { try store.previewImport(package, mode: mode) }
        }.value
        switch result {
        case .success(let summary):
            var notes: [String] = []
            var diff: SettingsBackup.Diff?
            if let value = package.backup.settings {
                do {
                    diff = try settings.restoreDiff(value.jsonData(), replacing: mode == .replace)
                } catch {
                    notes.append("Настройки в копии не читаются — останутся как есть")
                }
            }
            if let note = equalizerNote(package.backup) { notes.append(note) }
            model.importState = .preview(
                BackupModel.Preview(
                    package: package, summary: summary, settings: diff,
                    notes: notes))
        case .failure(let error):
            model.importState = .failed(BackupModel.describe(error, failed: "Копия не читается"))
            closeImportAccess()
        }
    }

    /// «Импортировать» / «Заменить всё»: файлы, одна транзакция; потом настройки, эквалайзер, стили, очередь загрузок.
    func runImport() {
        guard case .preview(let preview) = backup.importState, !backup.isBusy else { return }
        let (store, mode, model) = (self.store, backup.mode, backup)
        let package = preview.package
        let cancel = BackupCancel()
        model.cancel = cancel
        model.importState = .running(BackupProgress())
        model.task = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try store.importBackup(
                        package, mode: mode, isCancelled: { cancel.isCancelled },
                        progress: { progress in
                            Task { @MainActor in model.importProgress(progress) }
                        })
                }
            }.value
            switch result {
            case .success(let report):
                let notes = applyOwnedSections(package.backup, mode: mode)
                model.importState = .done(BackupModel.Outcome(report: report, notes: notes))
                closeImportAccess()
                model.task = nil
                // Ожидающие из копии — в «Загрузки»; экраны, которые читают базу не подпиской, — заново.
                await downloadJobs.pump()
                await yandex.reload()
                await follows.load()
                await storage.refreshSnapshots()
                await stats.refresh(force: true)
                runSquareCovers()  // обложки из копии могли быть кадрами 16:9
            case .failure(let error):
                model.task = nil
                if error as? BackupError == .cancelled {
                    model.importState = .preview(preview)
                } else {
                    model.importState = .failed(
                        BackupModel.describe(error, failed: "Импорт не вышел, библиотека как была"))
                    closeImportAccess()
                }
            }
        }
    }

    /// Закрыть импорт: доступ к выбранному и распакованный архив — прочь.
    func closeImport() {
        guard !backup.isBusy else { return }
        closeImportAccess()
        backup.importState = .idle
    }

    private func closeImportAccess() {
        if let url = backup.scopedURL {
            url.stopAccessingSecurityScopedResource()
            backup.scopedURL = nil
        }
        if let scratch = backup.scratch {
            try? FileManager.default.removeItem(at: scratch)
            backup.scratch = nil
        }
    }

    /// Эквалайзер копии не применится — почему (до импорта).
    private func equalizerNote(_ copy: LibraryBackup) -> String? {
        guard let value = copy.equalizer else { return nil }
        do {
            _ = try EQStore.decodeBackup(value.jsonData())
            return nil
        } catch EQBackupError.newerSchema {
            return "Эквалайзер в копии из более новой версии приложения — останется как есть"
        } catch {
            return "Эквалайзер в копии не читается — останется как есть"
        }
    }

    /// После библиотеки: настройки, эквалайзер (через контроллер — он единственный пишет `equalizer.json`), стили
    /// миксапов, строки других источников. «Объединить» — своё важнее; «Заменить всё» — как в копии.
    private func applyOwnedSections(_ copy: LibraryBackup, mode: ImportMode) -> [String] {
        let replacing = mode == .replace
        var notes: [String] = []
        if let value = copy.settings {
            do {
                let diff = try settings.restore(value.jsonData(), replacing: replacing)
                if diff.count > 0 { notes.append("Настройки: \(Self.settingsText(diff))") }
            } catch {
                notes.append(BackupModel.describe(error, failed: "Настройки не применились"))
            }
        }
        if let value = copy.equalizer {
            do {
                let document = try EQStore.decodeBackup(value.jsonData())
                eq.restore(replacing ? document : eq.document.merging(document))
                notes.append(
                    replacing
                        ? "Эквалайзер — как в копии"
                        : "Эквалайзер: профили и выходы из копии добавлены")
            } catch EQBackupError.newerSchema {
                notes.append(
                    "Эквалайзер в копии из более новой версии приложения — оставлен как был")
            } catch {
                notes.append(BackupModel.describe(error, failed: "Эквалайзер не применился"))
            }
        }
        if case .object(let projects)? = copy.sections[Self.mashupStylesSection] {
            let styleStore = mashups.styleStore
            var failed = 0
            for (projectID, value) in projects {
                guard let data = try? value.jsonData(),
                    let styles = try? JSONDecoder().decode(MashupStyles.self, from: data)
                else {
                    failed += 1
                    continue
                }
                // «Объединить»: свой стиль проекта не перетирается.
                guard replacing || styleStore.styles(projectID: projectID).isEmpty else { continue }
                if (try? styleStore.save(styles, projectID: projectID)) == nil { failed += 1 }
            }
            if failed > 0 { notes.append("Стили миксапов: \(failed) не применились") }
        }
        if case .object(let pairs)? = copy.sections[Self.sourceAliasesSection] {
            let aliases = sources.aliases
            for (key, value) in pairs {
                guard let target = value.stringValue, replacing || aliases.target(of: key) == nil
                else { continue }
                aliases.set(key, to: target)
            }
        }
        return notes
    }

    static func settingsText(_ diff: SettingsBackup.Diff) -> String {
        var parts: [String] = []
        if !diff.added.isEmpty { parts.append("добавлено \(diff.added.count)") }
        if !diff.changed.isEmpty { parts.append("изменено \(diff.changed.count)") }
        if !diff.removed.isEmpty { parts.append("сброшено к умолчанию \(diff.removed.count)") }
        return parts.joined(separator: ", ")
    }
}
