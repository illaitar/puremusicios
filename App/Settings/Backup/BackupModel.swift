import Foundation
import Library
import Observation
import Presentation
import Settings
import Synchronization

/// Флажок отмены фонового прохода (экспорт, импорт): ставится с главного потока, читается из фона между файлами.
final class BackupCancel: Sendable {
    private let flag = Mutex(false)
    func cancel() { flag.withLock { $0 = true } }
    var isCancelled: Bool { flag.withLock { $0 } }
}

/// План 23: состояние экранов «Экспорт библиотеки» и «Импорт». Работа — в `AppModel+Backup`.
@MainActor @Observable
final class BackupModel {
    enum ExportState {
        case idle
        case running(BackupProgress)
        /// Папка копии во временной папке приложения (Caches/Export), её размер.
        case done(folder: URL, bytes: Int64)
        case failed(String)
    }

    enum ZipState {
        case none
        case making
        case ready(URL, bytes: Int64)
        case failed(String)
    }

    struct Preview {
        var package: BackupPackage
        var summary: ImportSummary
        /// Что изменится в настройках; nil — в копии их нет.
        var settings: SettingsBackup.Diff?
        /// Почему эквалайзер или настройки копии не применятся (честно, до импорта).
        var notes: [String]
    }

    struct Outcome {
        var report: ImportReport
        /// Что применилось помимо библиотеки (настройки, эквалайзер, стили миксапов) и что нет.
        var notes: [String]
    }

    enum ImportState {
        case idle
        case opening
        case preview(Preview)
        case running(BackupProgress)
        case done(Outcome)
        case failed(String)
    }

    var estimate: BackupEstimate?
    var estimateError: String?
    /// Свободно на телефоне (для «Полного»).
    var freeBytes: Int64?
    var export: ExportState = .idle
    var zip: ZipState = .none
    /// Итог «Сохранить в Файлы».
    var exportMessage: String?
    var importState: ImportState = .idle
    var mode: ImportMode = .merge

    @ObservationIgnored var cancel = BackupCancel()
    @ObservationIgnored var task: Task<Void, Never>?
    /// Выбранный в «Файлах» адрес с открытым доступом (папка копии читается, пока идёт импорт).
    @ObservationIgnored var scopedURL: URL?
    /// Распакованный архив (Caches/Import/<id>).
    @ObservationIgnored var scratch: URL?

    var isBusy: Bool { task != nil }

    func exportProgress(_ progress: BackupProgress) {
        if case .running = export { export = .running(progress) }
    }

    func importProgress(_ progress: BackupProgress) {
        if case .running = importState { importState = .running(progress) }
    }

    /// Текст сбоя копии: свои ошибки — своими словами, остальное — «что не вышло: причина».
    nonisolated static func describe(_ error: Error, failed action: String) -> String {
        if let backup = error as? BackupError { return backup.messageRU }
        return ErrorText.describe(error, failed: action)
    }
}
