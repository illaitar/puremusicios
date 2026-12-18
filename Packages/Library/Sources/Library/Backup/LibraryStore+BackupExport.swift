import Foundation
import GRDB
import Core

/// План 23: снимок библиотеки для `library.json` — одной транзакцией чтения.
extension LibraryStore {
    /// Документ копии без файлов (`files` дописывает `LibraryExporter`): все таблицы реестра `BackupTables`,
    /// переносимые источники, правки анализа. `settings`, `equalizer` и `sections` — разделы владельцев вне базы.
    public func exportBackup(level: BackupLevel, appVersion: String? = nil, appBuild: String? = nil,
                             settings: BackupValue? = nil, equalizer: BackupValue? = nil,
                             sections: [String: BackupValue] = [:], now: Date = .now) throws -> LibraryBackup {
        try db.read { db in
            var backup = LibraryBackup(appVersion: appVersion, appBuild: appBuild, exportedAt: Self.likeStamp(now),
                                       level: level, settings: settings, equalizer: equalizer, sections: sections)
            backup.schema = (try? String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")) ?? []
            for table in try BackupTables.exportable(db) {
                let rows = try Self.backupRows(db, table: table)
                backup.tables[table] = rows
                backup.counts[table] = rows.count
            }
            backup.sources = try Self.backupSources(db)
            backup.analysisEdits = try Self.backupAnalysisEdits(db)
            backup.counts["sources"] = backup.sources.count
            backup.counts["analysisEdits"] = backup.analysisEdits.count
            return backup
        }
    }

    /// Строки таблицы в порядке вставки (rowid). Таблица без rowid — как отдаёт SQLite.
    static func backupRows(_ db: Database, table: String) throws -> [BackupRow] {
        let quoted = table.quotedDatabaseIdentifier
        let rows: [Row]
        do {
            rows = try Row.fetchAll(db, sql: "SELECT * FROM \(quoted) ORDER BY rowid")
        } catch {
            rows = try Row.fetchAll(db, sql: "SELECT * FROM \(quoted)")
        }
        return rows.map { row in
            var out: BackupRow = [:]
            for (column, value) in row { out[column] = BackupValue(value) }
            return out
        }
    }

    /// Источники всех треков: скачанных (паспорт) и ожидающих (`track_pending`).
    static func backupSources(_ db: Database) throws -> [BackupSource] {
        try Row.fetchAll(db, sql: """
            SELECT track_id, provider, provider_id FROM passport
            UNION ALL
            SELECT track_id, provider, provider_id FROM track_pending
            """).map { row in
            let provider: String = row["provider"]
            let id: String = row["provider_id"]
            return BackupSource(trackId: row["track_id"], provider: provider, providerId: id,
                                url: sourceURL(provider: provider, providerID: id),
                                redownloadable: isRedownloadable(provider))
        }
    }

    /// Правки «Темп ×2/÷2» и сдвиг сильной доли у текущих версий.
    static func backupAnalysisEdits(_ db: Database) throws -> [AnalysisEdit] {
        try Row.fetchAll(db, sql: """
            SELECT ta.track_id, ta.file_version_id, ta.user_tempo_fix, ta.user_downbeat_shift,
                   p.provider || ':' || p.provider_id AS source
            FROM track_analysis ta
            JOIN file_version fv ON fv.id = ta.file_version_id AND fv.is_current = 1
            LEFT JOIN passport p ON p.track_id = ta.track_id
            WHERE ta.user_tempo_fix IS NOT NULL OR ta.user_downbeat_shift != 0
            ORDER BY ta.rowid
            """).map { row in
            AnalysisEdit(trackId: row["track_id"], fileVersionId: row["file_version_id"], source: row["source"],
                         tempoFix: row["user_tempo_fix"], downbeatShift: row["user_downbeat_shift"])
        }
    }

    /// Сетевые источники: трек можно перекачать по паспорту. Свои файлы и рендеры миксапов — нет.
    public static func isRedownloadable(_ provider: String) -> Bool {
        guard let provider = Provider(rawValue: provider) else { return false }
        switch provider {
        case .youtube, .bandcamp, .archive, .jamendo, .yandex, .soundcloud: return true
        case .fileImport, .mashup, .zaycev: return false
        }
    }

    /// Страница источника: YouTube Music, Internet Archive (`идентификатор/файл`), Jamendo, Яндекс Музыка (план 29),
    /// SoundCloud (план 30: id `«<число>/<путь страницы>»`, без пути — нет); Bandcamp — если id — ссылка.
    public static func sourceURL(provider: String, providerID: String) -> String? {
        switch Provider(rawValue: provider) {
        case .youtube?: return "https://music.youtube.com/watch?v=\(providerID)"
        case .archive?:
            let identifier = providerID.split(separator: "/", maxSplits: 1).first.map(String.init) ?? providerID
            return "https://archive.org/details/\(identifier)"
        case .jamendo?: return "https://www.jamendo.com/track/\(providerID)"
        case .yandex?: return "https://music.yandex.ru/track/\(providerID)"
        case .zaycev?:
            guard let id = Int(providerID), id > 0 else { return nil }
            return "https://zaycev.net/pages/\(id / 100)/\(id).shtml"
        case .soundcloud?:
            let path = providerID.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init)
            return path.map { "https://soundcloud.com/\($0)" }
        case .bandcamp?: return providerID.hasPrefix("http") ? providerID : nil
        default: return nil
        }
    }
}
