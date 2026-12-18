import Core
import Downloader
import Equalizer
import Library
import Player
import Recognizer
import Settings
import Sourcing

@MainActor
enum AppAssembly {
    struct Sources {
        let bytes: ByteStore
        let source: YouTubeSource
        let downloads: DownloadQueue
        let settings: SettingsStore
        let covers: CoverStore
        let stack: SourceStack
    }

    static func makeSources(paths: StoragePaths, store: LibraryStore) -> Sources {
        // План 19: одно хранилище байтов потоков (Caches/Streams) на приложение — плеер, радио, поиск, сохранение.
        let bytes = ByteStore(paths: paths)
        let source = YouTubeSource(
            log: { line in DebugLog.appendAsync(line, paths: paths) }, bytes: bytes)
        source.watchNetwork()  // ссылки потока привязаны к IP: смена сети сбрасывает их кэш
        let downloads = DownloadQueue(
            source: source, store: store, covers: CoverStore(paths: paths), bytes: bytes)
        // План 06: источники собираются до `self.search` — поиску нужны они, им — настройки.
        let settings = SettingsStore()
        let covers = CoverStore(paths: paths)
        let sources = SourceStack(
            youtube: source, youtubeQueue: downloads,
            preferences: SourcePreferences(settings, yandex: AppModel.initialYandexAccess()),
            paths: paths, store: store, covers: covers, yandexToken: { AppModel.yandexToken() })
        return Sources(
            bytes: bytes, source: source, downloads: downloads, settings: settings,
            covers: covers, stack: sources)
    }

    static func makePlayback(paths: StoragePaths, settings: SettingsStore, bytes: ByteStore)
        -> (player: PlayerEngine, eq: EQController)
    {
        let eq = EQController(paths: paths)
        // Сохранённые треки — свой движок без пауз (план 10b): узел зовёт эквалайзер на каждом куске элемента.
        // audioMix остаётся для AVQueuePlayer: им играют потоки и сохранённые треки при выключенном «Новом движке».
        let node = eq.engine.node
        let processor = EngineProcessor(
            process: EQNode.process,
            makeContext: {
                node.makeContext(itemID: $0, gainDB: $1, peakDB: $2, sampleRate: $3, channels: $4)
            },
            freeContext: { node.freeContext($0) })
        // «Новый движок» в «Настройках» (по умолчанию включён): выключен — сохранённые треки играет AVQueuePlayer, как
        // до 10b. Стартовое значение — здесь, дальше плеер следует за настройкой (`follow` ниже).
        let initialNorm = LoudnessNormalization(rawValue: settings[.loudnessNormalization]) ?? .off
        let player = PlayerEngine(
            paths: paths, audioMix: eq.audioMixFactory,
            streamAudioMix: EQConstants.streamsUseTap ? eq.audioMixFactory : nil,
            wantsAudioMix: { eq.wantsTap }, savedTracks: .engine(processor),
            useLocalEngine: settings[.localEngine],
            loudnessNormalization: initialNorm)
        player.follow(useLocalEngine: { settings[.localEngine] })
        player.follow(loudnessNormalization: {
            LoudnessNormalization(rawValue: settings[.loudnessNormalization]) ?? .off
        })
        // План 19: поток с Opus играет свой движок (эквалайзер, стык без паузы); «Новый движок» выключен — AVPlayer.
        player.byteStore = bytes
        // Нужность tap сменилась (вкл/выкл, «Ровный»): на своём движке ничего не пересобирается — эквалайзер
        // переключается внутри узла; на AVQueuePlayer сохранённый трек пересобирается с той же секунды; поток — никогда:
        // с tap он доигрывает в обходе, без tap эквалайзер включится со следующего трека.
        eq.onTapNeedChange = { [weak player, weak eq] _ in
            guard let player else { return }
            Task {
                if case .streamKept(hasMix: false) = await player.reloadAudioMix() {
                    eq?.noteStreamWithoutTap()
                }
            }
        }
        eq.isPlaying = { [weak player] in player?.isPlaying ?? false }
        return (player, eq)
    }
}
