import Analysis
import Core
import Foundation
import Library
import Synchronization

/// Кэш анализов для переходов по битам (план 12). Планировщик и порядок зовутся на главном потоке и берут только
/// готовое — ни базы, ни DSP. Чего нет — грузится в фоне, и `changed()` зовётся, когда появилось новое.
/// - признаки (`TransitionTraits`) треков библиотеки — из `track_analysis` (`warm`);
/// - полные анализы — 8 последних, ключ — трек и путь файла (перепаковка — новый ключ). Анализа нет в базе —
///   `AnalysisService.analysis` считает его сейчас и пишет, как у «живой обложки»;
/// - анализы потоков, скачанных целиком, — 24 последних, по одному в фоне.
/// Не вышло (файл не читается) — до конца сессии не повторяется, причина — в debug.log.
public final class TransitionLibrary: Sendable {
    public static let analysisCapacity = 8
    public static let streamCapacity = 24

    private struct StreamJob {
        let videoID: String
        let url: URL
        let stop = CancelFlag()
    }

    private struct State {
        var traits: [String: TransitionTraits] = [:]
        /// Треки, чьи признаки уже прочитаны из базы.
        var known: Set<String> = []
        /// Треки, чьи признаки читаются сейчас.
        var reading: Set<String> = []
        /// Число записей в `track_analysis` на момент последнего массового прогрева (повторный без новых — пропуск).
        var lastBulkCount: Int?
        var lastBulkChecked: Set<String> = []
        /// LRU: свежие в конце.
        var analyses: [(key: String, analysis: TrackAnalysis)] = []
        var streams: [(videoID: String, analysis: TrackAnalysis)] = []
        var loading: Set<String> = []
        var failed: Set<String> = []
        var streamQueue: [StreamJob] = []
        var activeStream: StreamJob?
        var wantedVideos: Set<String>?
        var streamWorker = false
    }

    private let service: AnalysisService
    private let scratchDirectory: URL
    private let changed: @Sendable () -> Void
    private let state = Mutex(State())

    public init(service: AnalysisService, scratchDirectory: URL, changed: @escaping @Sendable () -> Void) {
        self.service = service
        self.scratchDirectory = scratchDirectory
        self.changed = changed
    }

    /// Признаки трека библиотеки; nil — анализа ещё нет или он неуверенный.
    public func traits(trackID: String) -> TransitionTraits? {
        state.withLock { $0.traits[trackID] }
    }

    /// Полный анализ текущей версии трека; nil — ещё нет (загрузка пошла в фоне) или не вышло.
    public func analysis(for track: LibraryTrack) -> TrackAnalysis? {
        let key = "\(track.id)|\(track.fileRelativePath)"
        let (cached, load) = state.withLock { s -> (TrackAnalysis?, Bool) in
            if let i = s.analyses.firstIndex(where: { $0.key == key }) {
                let entry = s.analyses.remove(at: i)
                s.analyses.append(entry)
                return (entry.analysis, false)
            }
            guard !s.failed.contains(key), !s.loading.contains(key) else { return (nil, false) }
            s.loading.insert(key)
            return (nil, true)
        }
        if load { self.load(track, key: key) }
        return cached
    }

    /// Признаки треков библиотеки — из `track_analysis`, в фоне. Уже прочитанные не перечитываются; при массовом
    /// прогреве делается один пакетный SQL-запрос вместо N+1 транзакций.
    public func warm(_ tracks: [LibraryTrack]) {
        let (pending, prevBulkCount) = state.withLock { s -> ([LibraryTrack], Int?) in
            let pending = tracks.filter { !s.known.contains($0.id) && !s.reading.contains($0.id) }
            s.reading.formUnion(pending.map(\.id))
            return (pending, s.lastBulkCount)
        }
        guard !pending.isEmpty else { return }
        let store = service.store
        Task.detached(priority: .utility) { [self] in
            var found: [String: TransitionTraits] = [:]
            var read: Set<String> = []
            var bulkCount: Int?
            if pending.count > 16 {
                let currentCount = try? store.analysisCount()
                let unchanged = currentCount != nil && currentCount == prevBulkCount && state.withLock { s in
                    pending.allSatisfy { s.lastBulkChecked.contains($0.id) }
                }
                if !unchanged, let records = try? store.currentAnalyses() {
                    bulkCount = currentCount
                    for track in pending {
                        guard let record = records[track.id],
                              let analysis = try? TrackAnalysis(record: record) else { continue }
                        read.insert(track.id)
                        if let traits = TransitionTraits(analysis, gainDB: track.gainDB) { found[track.id] = traits }
                    }
                }
            } else {
                for track in pending {
                    guard let record = try? store.currentAnalysis(trackID: track.id),
                          let analysis = try? TrackAnalysis(record: record) else { continue }
                    read.insert(track.id)
                    if let traits = TransitionTraits(analysis, gainDB: track.gainDB) { found[track.id] = traits }
                }
            }
            state.withLock { s in
                let ids = pending.map(\.id)
                s.reading.subtract(ids)
                s.known.formUnion(read)
                s.traits.merge(found) { _, new in new }
                if let bulkCount {
                    s.lastBulkCount = bulkCount
                    s.lastBulkChecked.formUnion(ids)
                }
            }
            if !found.isEmpty { changed() }
        }
    }

    /// Анализ потока, скачанного целиком; nil — ещё не посчитан или не вышел.
    public func streamAnalysis(videoID: String) -> TrackAnalysis? {
        state.withLock { s in
            guard let i = s.streams.firstIndex(where: { $0.videoID == videoID }) else { return nil }
            let entry = s.streams.remove(at: i)
            s.streams.append(entry)
            return entry.analysis
        }
    }

    /// Поток скачан целиком (fileURL — файл записи хранилища): посчитать анализ в фоне, по одному. Уже посчитан,
    /// ждёт или не вышел — ничего.
    public func prepareStream(videoID: String, fileURL: URL) {
        let start = state.withLock { s -> Bool in
            guard s.wantedVideos?.contains(videoID) != false,
                  !s.streams.contains(where: { $0.videoID == videoID }), !s.failed.contains("stream:\(videoID)"),
                  !s.streamQueue.contains(where: { $0.videoID == videoID }) else { return false }
            if let active = s.activeStream, active.videoID == videoID, !active.stop.isSet { return false }
            s.streamQueue.append(StreamJob(videoID: videoID, url: fileURL))
            guard !s.streamWorker else { return false }
            s.streamWorker = true
            return true
        }
        guard start else { return }
        Task.detached(priority: .utility) { [self] in await drainStreams() }
    }

    /// Очередь или пауза изменились: оставить только анализы, нужные для ближайших переходов.
    public func retainStreamAnalyses(for videoIDs: Set<String>) {
        state.withLock { s in
            s.wantedVideos = videoIDs
            s.streamQueue.removeAll { !videoIDs.contains($0.videoID) }
            if let active = s.activeStream, !videoIDs.contains(active.videoID) { active.stop.set() }
        }
    }

    // MARK: - Внутри

    private func load(_ track: LibraryTrack, key: String) {
        let service = self.service
        Task.detached(priority: .utility) { [self] in
            do {
                guard let version = try service.store.currentFileVersion(trackID: track.id) else {
                    throw LibraryError.trackNotFound(track.id)
                }
                let analysis = try await service.analysis(fileVersionID: version.id, trackID: track.id)
                state.withLock { s in
                    s.loading.remove(key)
                    s.analyses.append((key, analysis))
                    if s.analyses.count > Self.analysisCapacity { s.analyses.removeFirst() }
                    s.traits[track.id] = TransitionTraits(analysis, gainDB: track.gainDB)
                    s.known.insert(track.id)
                }
                changed()
            } catch {
                state.withLock { s in
                    s.loading.remove(key)
                    s.failed.insert(key)
                }
                DebugLog.append("transitions: анализ \(track.id) не получен: \(error)", paths: service.store.paths)
            }
        }
    }

    private func drainStreams() async {
        while let next = state.withLock({ s -> StreamJob? in
            guard !s.streamQueue.isEmpty else {
                s.streamWorker = false
                return nil
            }
            let first = s.streamQueue.removeFirst()
            s.activeStream = first
            return first
        }) {
            let scratch = scratchDirectory
            var analysis: TrackAnalysis?
            do {
                analysis = try await AnalysisService.offload(qos: .utility) { isCancelled in
                    try StreamAnalyzer.analyze(webm: next.url, scratchDirectory: scratch,
                                               isCancelled: { next.stop.isSet || isCancelled() })
                }
            } catch {
                if !next.stop.isSet {
                    DebugLog.append("transitions: анализ потока \(next.videoID) не получен: \(error)",
                                    paths: service.store.paths)
                }
            }
            let updated = state.withLock { s in
                s.activeStream = nil
                guard !next.stop.isSet else { return false }
                if let analysis {
                    s.streams.append((next.videoID, analysis))
                    if s.streams.count > Self.streamCapacity { s.streams.removeFirst() }
                    return true
                } else {
                    s.failed.insert("stream:\(next.videoID)")
                    return false
                }
            }
            if updated { changed() }
        }
    }
}
