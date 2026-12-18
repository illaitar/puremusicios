import AVFoundation
import Core
import Equalizer
import Foundation
import Library
import Player
import Presentation
import Recognizer
import Shazam
import Sourcing

/// «Распознать» в «Поиске»: сборка ShazamModel. Отпечаток считается на телефоне, сервису распознавания уходит только он
/// (без геолокации, часового пояса и cookie); узнанная песня ищется в YouTube Music, обложка без неё — в открытых
/// каталогах (iTunes, MusicBrainz, Deezer). В `AppModel.swift` — только свойство и строка в init.
extension AppModel {
    static func makeShazam(store: LibraryStore, player: PlayerEngine, eq: EQController, listening: Listening,
                           source: YouTubeSource, sources: SourceStack) -> ShazamModel {
        let audio = ShazamAudio(player: player, eq: eq, listening: listening)
        let mic = MicCapture()
        let client = ShazamClient()
        let lookup = MetadataLookup()
        let preferences = sources.preferences
        let model = ShazamModel(store: store, dependencies: ShazamModel.Dependencies(
            permission: { await ShazamAudio.permission() },
            begin: { try await audio.begin() },
            end: { await audio.end() },
            capture: { seconds in try mic.start(maxSeconds: seconds) },
            stopCapture: { mic.stop() },
            level: { mic.level },
            recognize: { signature in try await client.recognize(signature) },
            searchSongs: { query in
                guard preferences.current.isEnabled(.youtube) else { return nil }
                return try await source.search(query)
            },
            findCover: { title, artist in
                let found = await lookup.candidates(title: title, artist: artist, seconds: nil)
                return found.candidates.first { candidate in
                    candidate.coverURL != nil
                        && ShazamModel.isSameSong(title: title, artist: artist, as: candidate.title, by: candidate.artist)
                }?.coverURL
            }))
        Task { await model.observeHistory() }
        return model
    }
}

/// Аудиосессия на время записи. Своя музыка — на паузу (пауза дошла до движка), после — обратно, если играла.
/// Сессия — «запись и воспроизведение» с `mixWithOthers`: чужая музыка не глушится (её как раз и узнают), AirPods
/// остаются выходом A2DP, микрофон — телефона. Эквалайзер держит выход: мелькание порта не меняет профиль и не
/// показывает тост. После — категория запуска (`.playback`), неактивная сессия отпускает чужое аудио.
@MainActor
final class ShazamAudio {
    private let player: PlayerEngine
    private let eq: EQController
    private let listening: Listening
    private var active = false
    private var wasPlaying = false

    init(player: PlayerEngine, eq: EQController, listening: Listening) {
        self.player = player
        self.eq = eq
        self.listening = listening
    }

    /// Разрешение на микрофон: спрашивается при первом «Распознать», не при запуске.
    nonisolated static func permission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .denied: false
        default: await AVAudioApplication.requestRecordPermission()
        }
    }

    func begin() async throws {
        active = true
        listening.cancel()                      // поток, который ещё добывается, не заиграет посреди записи
        wasPlaying = player.isPlaying
        if wasPlaying { player.pause() }
        await player.settleEngine()
        eq.holdRoute()
        do {
            try Self.record(AVAudioSession.sharedInstance())
        } catch {
            throw ShazamError.micFailed(error.localizedDescription)
        }
    }

    func end() async {
        guard active else { return }
        active = false
        let session = AVAudioSession.sharedInstance()
        if !wasPlaying { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        try? session.setCategory(.playback, mode: .default)
        eq.releaseRoute()
        guard wasPlaying else { return }
        wasPlaying = false
        // Смена категории доходит до движка плеера уведомлением: продолжаем после него, а не вперёд.
        try? await Task.sleep(for: .milliseconds(150))
        if !player.isPlaying { player.resume() }
    }

    /// Запись: лучшие опции, которые примет система; не принял ни один набор — причина.
    private static func record(_ session: AVAudioSession) throws {
        let attempts: [AVAudioSession.CategoryOptions] = [
            [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay],
            [.mixWithOthers, .defaultToSpeaker],
            [.defaultToSpeaker],
        ]
        var failure: (any Error)?
        for options in attempts {
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: options)
                failure = nil
                break
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        try session.setActive(true)
    }
}
