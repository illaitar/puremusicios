import Foundation
import Core
import Library
import Player
import Presentation
import Sourcing
import UIKit

/// Перезапуск приложения: плеер возвращается к последнему треку НА ПАУЗЕ, с той же секунды (файл
/// Application Support/player-session.json, не база). Снимок пишется сразу при смене трека и очереди, паузе, перемотке;
/// раз в 5 с игры; при уходе в фон (и неактивности) и при выходе. Читается при запуске до первой записи; само не играет,
/// аудиосессию не трогает. Станция радио не восстанавливается: её строки остаются в очереди (с меткой «радио», когда
/// игру продолжат), конец очереди подхватывает «Продолжать похожим».
extension AppModel {
    /// Файл сессии: снимок плеера и то, что о его потоках знает приложение.
    struct SavedSession: Codable, Sendable {
        var player: PlayerSession
        /// Строки потоков очереди: по ним ссылка, «Сохранить», ♥ (`streamCandidates` после перезапуска пуст).
        var streams: [SavedCandidate]
        /// Места, поставленные радио (метка «радио»).
        var radioSlots: [UUID]
    }

    /// Строка источника в файле сессии (`Candidate` — без Codable).
    struct SavedCandidate: Codable, Sendable {
        var provider: Provider
        var providerID: String
        var title: String
        var artist: String?
        var album: String?
        var durationSeconds: Int?
        var thumbnailURL: URL?
        var albumBrowseID: String?
        var artists: [ArtistCredit]

        init(_ candidate: Candidate) {
            provider = candidate.provider
            providerID = candidate.providerID
            title = candidate.title
            artist = candidate.artist
            album = candidate.album
            durationSeconds = candidate.durationSeconds
            thumbnailURL = candidate.thumbnailURL
            albumBrowseID = candidate.albumBrowseID
            artists = candidate.artists
        }

        var candidate: Candidate {
            Candidate(provider: provider, providerID: providerID, title: title, artist: artist, album: album,
                      durationSeconds: durationSeconds, thumbnailURL: thumbnailURL, albumBrowseID: albumBrowseID,
                      artists: artists)
        }
    }

    /// Что прочитано при запуске вне главного потока.
    enum SessionLoad: Sendable {
        /// Файла нет, или он битый/старый (уже удалён).
        case none
        case session(SavedSession, tracks: [LibraryTrack], library: RadioLibrary?, podcasts: [String: PodcastState])
        /// Библиотека не прочиталась: файл не трогаем — следующий запуск попробует снова.
        case unreadable
    }

    /// Запись снимков: расписание и писатель файла.
    @MainActor final class SessionKeeper {
        let writer: PlayerSessionWriter<SavedSession>
        var schedule = PlayerSessionSchedule()
        /// Можно ли удалить файл, когда играть стало нечего (нет — библиотека не прочиталась при запуске).
        var mayRemove = true

        init(writer: PlayerSessionWriter<SavedSession>) {
            self.writer = writer
        }
    }

    /// Восстановить сессию прошлого запуска и дальше записывать текущую.
    func connectSession() {
        let paths = self.paths
        let log: @Sendable (String) -> Void = { line in DebugLog.appendAsync(line, paths: paths) }
        let file = PlayerSessionFile(url: paths.playerSessionURL, log: log)
        let keeper = SessionKeeper(writer: PlayerSessionWriter(file: file, log: log))
        let store = self.store
        Task { [weak self] in
            let load = await Task.detached(priority: .userInitiated) { () -> SessionLoad in
                guard let saved = file.load(SavedSession.self, isCurrent: { $0.player.isValid }) else { return .none }
                do {
                    let hasStreams = saved.player.entries.contains {
                        if case .stream = $0.item { true } else { false }
                    }
                    let podcasts = try store.podcastStates()
                    if hasStreams {
                        let all = try store.allTracks()
                        return .session(saved, tracks: all, library: RadioLibrary(all), podcasts: podcasts)
                    }
                    let ids = Set(saved.player.entries.compactMap { entry -> String? in
                        if case .track(let id) = entry.item { id } else { nil }
                    })
                    return .session(saved, tracks: try store.tracks(ids: ids), library: nil, podcasts: podcasts)
                } catch {
                    log("player session: библиотека не читается, сессия не восстановлена: \(error)")
                    return .unreadable
                }
            }.value
            guard let self else { return }
            switch load {
            case .none: break
            case .unreadable: keeper.mayRemove = false
            case .session(let saved, let tracks, let library, let podcasts):
                self.restoreSession(saved, tracks: tracks, library: library, podcasts: podcasts)
            }
            self.recordSession(keeper)
        }
    }

    private func restoreSession(_ saved: SavedSession, tracks: [LibraryTrack], library: RadioLibrary?,
                                podcasts: [String: PodcastState]) {
        // План 26: у подкаста продолжение — его собственное (`resumeOffset` читает состояния).
        if podcastStates.isEmpty { podcastStates = podcasts }
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let known = Dictionary(saved.streams.map { ($0.candidate.id, $0.candidate) }, uniquingKeysWith: { first, _ in first })
        let outcome = player.restore(saved.player, tracks: byID) { request in
            // Строки нет (и не вывести из id) — ссылку при игре не добыть: поток выпадает.
            guard let candidate = known[request.id] ?? Self.candidate(for: request) else { return nil }
            // Сохранён с тех пор — играет файлом.
            if let library, let track = library.match(candidate, key: libraryKey(for: candidate)) { return .track(track) }
            streamCandidates[candidate.id] = candidate
            return .stream(request)
        }
        DebugLog.append("player session: восстановлено \(outcome.restored), выпало \(outcome.dropped)"
                        + (outcome.currentDropped ? " (текущий выпал)" : "") + (outcome.skipped ? " — плеер уже занят" : "")
                        + ", снимок от \(saved.player.savedAt.formatted(.iso8601))", paths: paths)
        guard outcome.restored > 0, !saved.radioSlots.isEmpty else { return }
        // Метки «радио» (и окно радио наперёд, которое качает их потоки) — когда игру продолжат, не при запуске.
        let slots = Set(saved.radioSlots)
        let player = self.player
        Task { [weak self] in
            for await playing in Observations({ player.isPlaying }) where playing {
                guard let self else { return }
                let live = slots.intersection(player.queue.map(\.slot))
                if !live.isEmpty { self.radioSlots.formUnion(live) }
                return
            }
        }
    }

    /// Поток без сохранённой строки: «<provider>:<id>» → строка того источника (без альбома и каналов исполнителей).
    /// Свой файл (import) потоком не включить — nil.
    private static func candidate(for request: StreamRequest) -> Candidate? {
        guard let colon = request.id.firstIndex(of: ":"),
              let provider = Provider(rawValue: String(request.id[..<colon])),
              provider != .fileImport, provider != .mashup else { return nil }
        let providerID = String(request.id[request.id.index(after: colon)...])
        guard !providerID.isEmpty else { return nil }
        return Candidate(provider: provider, providerID: providerID, title: request.title, artist: request.artist,
                         album: request.album, durationSeconds: request.durationSeconds.map { Int($0.rounded()) },
                         thumbnailURL: request.artworkURL)
    }

    private func recordSession(_ keeper: SessionKeeper) {
        let player = self.player
        Task { [weak self] in
            // Позиция в замыкании — чтобы проснуться на тик игры; пишется по расписанию, не на каждый тик.
            for await (mark, _) in Observations({ (player.sessionMark, player.elapsedSeconds) }) {
                guard let self else { return }
                if keeper.schedule.isDue(mark, at: .now) { self.saveSession(keeper) }
            }
        }
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveSession(keeper) }
            }
        }
        // Выход: дописать сейчас — после него процесса уже не будет.
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveSession(keeper)
                keeper.writer.wait()
            }
        }
    }

    /// Снимок плеера → файл (кодирование и диск — вне главного потока). Играть нечего — файл удаляется.
    private func saveSession(_ keeper: SessionKeeper) {
        guard let snapshot = player.sessionSnapshot() else {
            if keeper.mayRemove { keeper.writer.send(nil) }
            return
        }
        keeper.mayRemove = true
        var seen = Set<String>()
        let streams = snapshot.entries.compactMap { entry -> SavedCandidate? in
            guard case .stream(let request) = entry.item, seen.insert(request.id).inserted,
                  let candidate = streamCandidates[request.id]
                      ?? listening.current.flatMap({ $0.id == request.id ? $0 : nil }) else { return nil }
            return SavedCandidate(candidate)
        }
        let slots = Set(snapshot.entries.map(\.slot))
        keeper.writer.send(SavedSession(player: snapshot, streams: streams,
                                        radioSlots: radioSlots.filter { slots.contains($0) }.sorted { $0.uuidString < $1.uuidString }))
    }
}
