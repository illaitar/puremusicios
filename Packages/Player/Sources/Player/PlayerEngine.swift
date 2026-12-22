import AVFoundation
import Foundation
import Observation
import os
#if os(iOS)
import UIKit
#endif
import Core
import Library

/// Выравнивание громкости треков библиотеки при воспроизведении (без перепаковки файлов).
public enum LoudnessNormalization: String, CaseIterable, Codable, Hashable, Sendable {
    /// Как в Яндекс Музыке / Apple Music по умолчанию: исходная громкость мастера (0 дБ).
    case off
    /// Как «Громко» в Spotify: цель −11 LUFS (только ослабление громче цели).
    case loud
    /// Стандарт −14 LUFS (исходный `track.gainDB` упаковщика).
    case standard

    /// Итоговое ослабление в дБ (≤ 0) по сохранённому `track.gainDB` (посчитанному к −14 LUFS).
    public func gainDB(for storedGainDB: Double) -> Double {
        switch self {
        case .off: 0
        case .loud: min(0, storedGainDB + 3)
        case .standard: min(0, storedGainDB)
        }
    }
}

/// Плеер (§3.2 спеки): экран блокировки и Пункт управления; играет либо очередь библиотеки (`queue`, `current`),
/// либо один поток для прослушки (`playStream`). Сохранённые треки — свой движок без пауз (`LocalEngine`, план 10b)
/// или AVQueuePlayer (`SavedTrackPlayback.queuePlayer` или переключатель `useLocalEngine` выключен); поток — всегда
/// AVQueuePlayer (+ tap эквалайзера).
@MainActor @Observable
public final class PlayerEngine {
    public typealias ArtworkTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// Фабрика AVAudioMix для элемента (эквалайзер, план 10): дорожка, громкость трека (dB, ≤ 0), id трека или потока.
    /// Player не знает, что внутри. nil — эквалайзер выключен: элемент без tap (склейка как без эквалайзера),
    /// громкость — `setVolume`. Бросила — элемент играет со старой громкостью `setVolume`.
    public typealias AudioMixFactory = @MainActor (AVAssetTrack, _ gainDB: Double, _ peakDB: Double?, _ itemID: String) throws
        -> AVAudioMix?

    /// Что сделала `reloadAudioMix` после смены ответа фабрики (эквалайзер включили или выключили).
    public enum AudioMixReload: Equatable, Sendable {
        /// Треки пересобраны с той же позиции (или ещё собираются — возьмут новый ответ фабрики).
        case rebuilt
        /// Играет поток: он не пересобирается никогда (ссылка googlevideo могла протухнуть, буфер пропал бы).
        /// hasMix — есть ли у его элемента микс фабрики: нет — новый ответ подействует со следующего элемента.
        case streamKept(hasMix: Bool)
        /// Ничего не играет — пересобирать нечего.
        case idle
        /// Сохранённые треки на своём движке (план 10b): эквалайзер включается и выключается внутри обработки
        /// элемента (выключен — обход бит в бит), очередь не пересобирается — подействовало сразу.
        case live
    }

    /// Чем играют сохранённые треки (план 10b).
    public enum SavedTrackPlayback: Sendable {
        /// AVQueuePlayer: громкость и эквалайзер — `audioMix` (tap; с эквалайзером на стыке пауза).
        case queuePlayer
        /// Свой AVAudioEngine без пауз между треками. processor — обработка элемента (эквалайзер), nil — только
        /// громкость трека. outputVolume < 1 — тихо (тесты). Аварийный переключатель — `useLocalEngine`.
        case engine(EngineProcessor?, outputVolume: Float = 1)
    }

    /// Сколько следующих треков стоит в движке за текущим (стык без пауз даже у коротких треков).
    static let upcomingCount = 2

    public private(set) var queue: [QueueEntry] = []
    public private(set) var currentIndex: Int?
    public private(set) var isPlaying = false
    public private(set) var elapsedSeconds: Double = 0
    /// Последняя ошибка воспроизведения; сбрасывается новым `play` или `playStream`.
    public private(set) var failure: PlayerError?
    /// План 19: поток на своём движке ждёт байт («Буферизация…»); играть продолжит сам.
    public private(set) var isBuffering = false
    /// План 26: скорость текущего элемента (подкаст — выбранная, музыка и потоки — 1). Экран блокировки — с ней.
    public private(set) var playbackRate: Double = 1
    /// Сколько было перемоток: снимок сессии пишется сразу после каждой (`sessionMark`).
    public private(set) var seekCount = 0
    /// Сколько раз у трека очереди заменили звук (`replaceAudio`): снимок сессии пишется сразу — позиция могла смениться.
    public private(set) var audioSwapCount = 0
    /// Сессия прошлого запуска (`restore`) стоит на паузе с этой секунды, но ещё ничего не собрано: ни файла, ни ссылки,
    /// ни аудиосессии. «Играть» собирает текущий отсюда; nil — обычное состояние.
    public private(set) var restoredPosition: Double?
    /// Поток для прослушки, если играет он: тогда очередь пуста и `current` == nil.
    private var stream: StreamItem?
    /// Перемешано: `queue` — перемешанный порядок, исходный хранится отдельно.
    public private(set) var isShuffled = false
    public private(set) var repeatMode: RepeatMode = .off
    /// Аварийный переключатель (план 10b): сохранённые треки — свой движок (true) или AVQueuePlayer ровно как до 10b
    /// (false). Без движка (`SavedTrackPlayback.queuePlayer`) ни на что не влияет. Менять — `setUseLocalEngine`.
    public private(set) var useLocalEngine: Bool
    /// Выравнивание громкости сохранённых треков: по умолчанию `.standard` в тестах, в приложении — из настроек (`.off`).
    public private(set) var loudnessNormalization: LoudnessNormalization

    public var current: LibraryTrack? { currentEntry?.track }

    /// Поток очереди собирается (ссылка, голова записи): тап уже показал трек — мини-плеер показывает «Загружаю…»,
    /// пока не зазвучит. Трек библиотеки стартует за доли секунды — для него не показываем.
    public var isLoadingStream: Bool { isStarting && currentEntry?.isStream == true }

    /// Текущий элемент очереди: трек библиотеки или поток (план 16).
    public var currentEntry: QueueEntry? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    /// Что играет: поток прослушки, текущий трек библиотеки или поток очереди.
    public var nowPlaying: NowPlayingInfo? {
        if let stream { return NowPlayingInfo(stream: stream) }
        guard let entry = currentEntry else { return nil }
        switch entry.content {
        case .track(let track): return NowPlayingInfo(track: track, durationSeconds: fileDuration)
        case .stream(let request): return NowPlayingInfo(request: request, exactDuration: exactDurations[entry.slot])
        }
    }

    @ObservationIgnored private let paths: StoragePaths
    @ObservationIgnored private let audioMix: AudioMixFactory?
    @ObservationIgnored private let streamAudioMix: AudioMixFactory?
    /// Нужен ли микс фабрики сейчас (эквалайзер включён): нет — дорожки ради фабрики не грузятся (M10). nil — всегда.
    @ObservationIgnored private let wantsAudioMix: (@MainActor () -> Bool)?
    /// У элемента потока есть микс фабрики (tap): поток не пересобирается, так что это решено при его сборке.
    @ObservationIgnored private var streamHasMix = false
    /// Шов для тестов: сборка элемента трека ждёт здесь (гонки пересборок без `Task.yield()`).
    @ObservationIgnored var itemHook: (@MainActor (String) async -> Void)?
    /// Активация аудиосессии (шов для тестов). Только когда звук действительно пойдёт — иначе глохнет чужой звук.
    @ObservationIgnored var sessionActivator: @MainActor () -> Void = { PlayerEngine.activateAudioSession() }
    /// Снятые элементы отпускают tap через 1 с.
    @ObservationIgnored private var releaser: TapReleaser!
    /// С какой позиции собирается первый элемент в `start` (пересборка при включении и выключении эквалайзера).
    @ObservationIgnored private var startPosition: Double = 0
    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private var itemIndex: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var publishedKey: String?
    /// Последнее намерение пользователя: играть (true) или пауза (false).
    @ObservationIgnored private var wantsPlaying = false
    /// Идёт сборка очереди в `start`: пока первый элемент грузится, isPlaying отражает намерение. Наблюдаемое:
    /// на нём держится `isLoadingStream` (мини-плеер).
    private var isStarting = false
    /// Элемент AVQueuePlayer, который играет поток (`stream`).
    @ObservationIgnored private var streamPlayerItem: AVPlayerItem?
    /// Миниатюра потока для экрана блокировки, скачанная один раз.
    @ObservationIgnored private let remoteArtwork: RemoteArtwork
    /// Квадрат для экрана блокировки — готовится вне главного потока.
    @ObservationIgnored let lockScreenArtwork: LockScreenArtwork
    /// Загрузка миниатюры потока (шов для тестов). Запрос всегда без cookie.
    @ObservationIgnored var artworkTransport: ArtworkTransport = { try await URLSession.shared.data(for: $0) }
    /// Сколько ждать, пока поток станет играбельным: зависшее соединение с googlevideo — честная ошибка сети,
    /// а не «ищем» до таймаута самого AVFoundation (шов для тестов).
    @ObservationIgnored var streamReadyTimeout: Duration = .seconds(15)
    /// Поток, чья готовность ещё проверяется в `playStream`: новое поколение бросает его загрузку.
    @ObservationIgnored private var loadingStreamAsset: AVURLAsset?
    /// Очередь в исходном порядке (как пришла в `play`), чтобы выключить перемешивание.
    @ObservationIgnored private var originalOrder: [QueueEntry] = []
    /// Как перемешивать (шов для тестов).
    @ObservationIgnored var shuffler: @MainActor (inout [QueueEntry]) -> Void = { $0.shuffle() }
    /// Шов для проверки опубликованного в Now Playing: (что играет, прошло секунд, скорость).
    @ObservationIgnored var nowPlayingSink: @MainActor (NowPlayingInfo?, Double, Double) -> Void
    /// Есть ли что играть (трек или поток) — читается из обработчиков удалённых команд с произвольной очереди.
    @ObservationIgnored nonisolated let hasCurrent = OSAllocatedUnfairLock(initialState: false)
    /// Ссылки потоков очереди (приложение: тот же путь, что у прослушки). nil — поток в очереди не сыграет
    /// («Поток не воспроизводится»).
    @ObservationIgnored public var streamLinks: StreamLinks?
    /// Точная длительность потоков очереди по месту (из ссылки) — для экрана и экрана блокировки.
    @ObservationIgnored private var exactDurations: [UUID: Double] = [:]
    /// Слоты потоков очереди, чей элемент собран с миксом фабрики (как `streamHasMix` у прослушки): `reloadAudioMix`.
    @ObservationIgnored private var mixedStreamSlots: Set<UUID> = []
    /// Дописывание остановилось перед потоком, до которого очередь ещё не дошла: продолжить, когда он станет следующим.
    @ObservationIgnored private var appendResumesAt: Int?
    @ObservationIgnored private var streamDeferredUntilStart: UUID?
    @ObservationIgnored private var streamPreparationRevision = 0
    @ObservationIgnored private var streamRoutingChangePending = false
    /// Место потока очереди, чья ссылка уже добывается заранее (`prefetchFollowingStream`): один раз на место.
    @ObservationIgnored private var prefetchedSlot: UUID?
    /// План 19: общее хранилище байтов потоков. Есть — поток с Opus играет свой движок; nil — AVQueuePlayer.
    @ObservationIgnored public var byteStore: ByteStore?
    /// Готовые к движку потоки по месту в очереди: клиент воспроизведения записи и голова WebM.
    @ObservationIgnored private var prepared: [UUID: StreamTrack] = [:]
    @ObservationIgnored private var preparedFromYouTubeCache: Set<UUID> = []
    /// Ссылка, уже добытая прослушкой (`playStream`): первый `prepareStream` берёт её без второго resolve.
    @ObservationIgnored private var knownLinks: [String: StreamLink] = [:]

    /// Свой движок сохранённых треков (nil — только AVQueuePlayer).
    @ObservationIgnored let local: LocalEngine?
    /// Очередь сохранённых треков сейчас на движке (решено в последнем `start` по `useLocalEngine`; стоп и поток —
    /// снимают).
    @ObservationIgnored private var engineActive = false
    /// Что стоит в движке: токен → индекс очереди. Токены уникальны: повтор одного трека — новый токен.
    @ObservationIgnored private var tokenIndex: [UInt64: Int] = [:]
    @ObservationIgnored private var currentToken: UInt64?
    /// Следующие за текущим в движке, по порядку.
    @ObservationIgnored private var upcomingTokens: [UInt64] = []
    @ObservationIgnored private var lastToken: UInt64 = 0
    /// Длительность текущего по файлу (движок): Now Playing точнее, чем durationMs библиотеки.
    @ObservationIgnored private var fileDuration: Double?
    /// План 12: элемент движка обрезан под переход — где он отдаст место следующему и длина его файла целиком.
    private struct Handoff: Equatable {
        let exit: Double
        let length: Double
    }

    /// План 12: обрезанные под переход элементы движка по токену (`LocalEngine.Event.handoff`).
    private var handoffs: [UInt64: Handoff] = [:]
    /// План 12: где текущий отдаст место следующему (переход по битам), с; nil — играет до конца.
    public var handoffSeconds: Double? { currentToken.flatMap { handoffs[$0]?.exit } }
    /// План 12: переход из первого во второй сосед очереди (приложение: `TransitionPlanner` по анализу и настройкам);
    /// nil — обычный стык без паузы.
    public typealias CrossfadePlanner = @MainActor (QueueEntry, QueueEntry) -> Crossfade?
    @ObservationIgnored public var transitionPlanner: CrossfadePlanner?
    /// План 12: порядок перемешанного хвоста (приложение: `HarmonicOrder`) — (перемешанные, кто играет перед ними) →
    /// те же места в новом порядке. nil или не те же места — как перемешал `shuffler`.
    @ObservationIgnored public var arrangeShuffled: (@MainActor ([QueueEntry], QueueEntry?) -> [QueueEntry])?
    /// План 26: скорость элемента очереди (приложение: подкаст — выбранная скорость, остальное — 1). nil — всё на 1×.
    /// Поток прослушки всегда на 1×. Сменили скорость или вид — `refreshPlaybackRate`.
    @ObservationIgnored public var rateFor: (@MainActor (QueueEntry) -> Double)?
    /// План 26: с какой секунды играть трек, выбранный с начала (приложение: сохранённая позиция подкаста); nil или 0 —
    /// с начала. Не действует на перемотку, пересборку с позиции и стык без паузы.
    @ObservationIgnored public var resumeOffset: (@MainActor (LibraryTrack) -> Double?)?
    /// План 26: скорость, последней отданная движку (`play(rate:)`, `setRate`).
    @ObservationIgnored private var engineRate = 1.0
    /// План 12: `refreshTransitions` пришёл, пока собирался старт, — пересчитать сразу после него.
    @ObservationIgnored private var transitionsStale = false
    /// Хвост очереди команд движку: каждая ждёт предыдущую (порядок нажатий = порядок в движке).
    @ObservationIgnored private var commandTail: Task<Void, Never>?
    @ObservationIgnored private var engineTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var tickInterval: Duration?
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    /// Сохранённые треки играет свой движок, а не AVQueuePlayer (и сейчас не поток прослушки на AVQueuePlayer).
    /// План 19: с хранилищем байтов поток очереди тоже на движке; без него — как в плане 16 (поток — AVQueuePlayer).
    private var onEngine: Bool {
        local != nil && engineActive && stream == nil && (byteStore != nil || currentEntry?.isStream != true)
    }

    public init(paths: StoragePaths, audioMix: AudioMixFactory? = nil, streamAudioMix: AudioMixFactory? = nil,
                wantsAudioMix: (@MainActor () -> Bool)? = nil, savedTracks: SavedTrackPlayback = .queuePlayer,
                useLocalEngine: Bool = true, loudnessNormalization: LoudnessNormalization = .standard) {
        self.paths = paths
        self.audioMix = audioMix
        self.streamAudioMix = streamAudioMix
        self.wantsAudioMix = wantsAudioMix
        self.useLocalEngine = useLocalEngine
        self.loudnessNormalization = loudnessNormalization
        switch savedTracks {
        case .queuePlayer:
            local = nil
        case .engine(let processor, let outputVolume):
            local = LocalEngine(processor: processor, outputVolume: outputVolume,
                                log: { DebugLog.append($0, paths: paths) })
        }
        let remoteArtwork = RemoteArtwork()
        self.remoteArtwork = remoteArtwork
        let lockScreenArtwork = LockScreenArtwork()
        self.lockScreenArtwork = lockScreenArtwork
        nowPlayingSink = { info, elapsed, rate in
            NowPlaying.publish(info, elapsedSeconds: elapsed, rate: rate, paths: paths, remote: remoteArtwork,
                               lockScreen: lockScreenArtwork)
        }
        player.actionAtItemEnd = .advance
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) {
            [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated { self.sync() }
        }
        NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated { self?.itemFailed(item, error: error) }
        }
        NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.itemDidPlayToEnd(item) }
        }
        NowPlaying.installCommands(for: self)
        // Квадрат обложки готов (вне главного потока) — экран блокировки получает его с текущей секундой.
        lockScreenArtwork.onReady = { [weak self] in
            guard let self else { return }
            publishedKey = nil
            sync()
        }
        releaser = TapReleaser(isQueued: { [player = self.player] item in player.items().contains { $0 === item } })
        if let local {
            // События движка (стык, сбой, пауза системой) — на главном.
            engineTasks.append(Task { [weak self] in
                for await event in local.events {
                    guard let self else { return }
                    self.handle(event)
                }
            })
            #if os(iOS)
            isInBackground = UIApplication.shared.applicationState == .background
            let center = NotificationCenter.default
            lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isInBackground = true
                    self.updateEngineTick()
                }
            })
            lifecycleObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isInBackground = false
                    if self.onEngine { self.sync() }
                    self.updateEngineTick()
                }
            })
            #endif
        }
    }

    isolated deinit {
        for task in engineTasks { task.cancel() }
        tickTask?.cancel()
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// Громкость 10^(gain/20), только ослабление (громкость AVAudioMix в диапазоне 0…1).
    public nonisolated static func volume(forGainDB gainDB: Double) -> Float {
        Float(min(1, pow(10, gainDB / 20)))
    }

    /// Играть tracks с позиции index; дальше по порядку без пауз.
    /// Если включено перемешивание: первым — выбранный трек, остальные перемешаны.
    public func play(_ tracks: [LibraryTrack], startAt index: Int) async {
        await play(entries: tracks.map { QueueEntry(.track($0)) }, startAt: index)
    }

    /// То же для треков библиотеки и потоков вперемешку (радио, план 14): поток собирается, когда стал следующим
    /// (план 16). Возвращает места элементов в порядке contents; index вне contents — ничего, [].
    @discardableResult
    public func play(_ contents: [QueueEntry.Content], startAt index: Int) async -> [UUID] {
        guard contents.indices.contains(index) else { return [] }
        let entries = contents.map { QueueEntry($0) }
        await play(entries: entries, startAt: index)
        return entries.map(\.slot)
    }

    private func play(entries: [QueueEntry], startAt index: Int) async {
        guard entries.indices.contains(index) else { return }
        stream = nil
        streamPlayerItem = nil
        originalOrder = entries
        exactDurations = [:]
        mixedStreamSlots = []
        if isShuffled {
            var rest = entries
            let first = rest.remove(at: index)
            shuffler(&rest)
            queue = [first] + arranged(rest, after: first)
        } else {
            queue = entries
        }
        failure = nil
        applyEndAction()
        await start(at: isShuffled ? 0 : index)
    }

    /// Вкл.: перемешать треки после текущего, текущий играет дальше. Выкл.: исходный порядок, текущий на своём месте в нём.
    /// Без очереди (ничего не играет или поток) меняется только режим — он применится к следующему `play`.
    public func setShuffle(_ on: Bool) {
        guard on != isShuffled else { return }
        isShuffled = on
        NowPlaying.reflect(shuffle: on)
        sync()                       // переставляем вокруг того, что играет сейчас, а не на прошлом тике
        guard let currentIndex, queue.indices.contains(currentIndex) else { return }
        let playing = queue[currentIndex]
        if on {
            var rest = Array(queue[(currentIndex + 1)...])
            shuffler(&rest)
            queue = Array(queue[...currentIndex]) + arranged(rest, after: playing)
        } else {
            queue = originalOrder
            self.currentIndex = originalOrder.firstIndex { $0.slot == playing.slot } ?? 0
        }
        rebuildUpcoming()
    }

    /// .all — после последнего трека первый; .one — текущий заново; у потока .all и .one — поток заново.
    public func setRepeat(_ mode: RepeatMode) {
        repeatMode = mode
        NowPlaying.reflect(repeat: mode)
        applyEndAction()
        if onEngine, !isStarting { refillUpcoming() }   // повтор меняет, что стоит за текущим
    }

    /// Аварийный переключатель (план 10b): свой движок (true) или AVQueuePlayer, как до 10b (false). Действует со
    /// следующего `start`; если трек библиотеки уже стоит (играет или на паузе) — очередь пересобирается на другом
    /// бэкенде с того же трека и той же секунды, пауза остаётся паузой. Поток не трогается: он всегда на AVQueuePlayer.
    public func setUseLocalEngine(_ on: Bool) async {
        guard on != useLocalEngine else { return }
        useLocalEngine = on
        // Поток очереди (план 16) всегда на AVQueuePlayer, как поток прослушки: переключатель — со следующего трека.
        guard local != nil, stream == nil, let currentIndex, queue.indices.contains(currentIndex),
              !queue[currentIndex].isStream else { return }
        if isStarting {
            // Первый элемент ещё собирается: заново с того же трека и той же позиции, уже на другом бэкенде.
            await start(at: currentIndex, autoplay: wantsPlaying, from: startPosition)
            return
        }
        sync()                       // позиция на момент переключения
        let loaded = onEngine ? currentToken != nil : player.currentItem != nil
        guard loaded, on != onEngine, let index = self.currentIndex else { return }   // доиграло — `resume` начнёт заново
        await start(at: index, autoplay: wantsPlaying, from: max(0, elapsedSeconds))
    }

    /// «Новый движок» в «Настройках» (приложение: `settings[.localEngine]`): read — наблюдаемое значение настройки.
    /// Первое значение — сразу, дальше каждое изменение → `setUseLocalEngine` (посреди трека — тот же трек с той же
    /// секунды). Задача живёт, пока её не отменят (у приложения — всё время).
    @available(iOS 26, macOS 26, *)
    @discardableResult
    public func follow(useLocalEngine read: @escaping @MainActor @Sendable () -> Bool) -> Task<Void, Never> {
        Task { [weak self] in
            for await on in Observations(read) {
                guard let self else { return }
                await self.setUseLocalEngine(on)
            }
        }
    }

    /// Сменить выравнивание громкости; если трек библиотеки играет или на паузе — перезапустить с той же секунды.
    public func setLoudnessNormalization(_ mode: LoudnessNormalization) async {
        guard mode != loudnessNormalization else { return }
        loudnessNormalization = mode
        guard stream == nil, currentEntry?.isStream == false else { return }
        if isStarting, let index = currentIndex {
            await start(at: index, autoplay: wantsPlaying, from: startPosition)
            return
        }
        sync()
        let loaded = onEngine ? currentToken != nil : player.currentItem != nil
        guard loaded, let index = currentIndex else { return }
        await start(at: index, autoplay: wantsPlaying, from: max(0, elapsedSeconds))
    }

    @available(iOS 26, macOS 26, *)
    @discardableResult
    public func follow(loudnessNormalization read: @escaping @MainActor @Sendable () -> LoudnessNormalization) -> Task<Void, Never> {
        Task { [weak self] in
            for await mode in Observations(read) {
                guard let self else { return }
                await self.setLoudnessNormalization(mode)
            }
        }
    }

    /// Убрать трек из очереди. Играет он — следующий (при повторе всего после последнего — первый), если некуда — стоп.
    /// Не текущий — очередь просто короче, игра не прерывается. Пауза остаётся паузой. Поток не трогается.
    public func remove(trackID: String) async {
        originalOrder.removeAll { $0.id == trackID }
        guard stream == nil, queue.contains(where: { $0.id == trackID }) else { return }
        guard let currentIndex, queue.indices.contains(currentIndex) else {
            queue.removeAll { $0.id == trackID }
            return
        }
        let playing = queue[currentIndex]
        if playing.id == trackID {
            let nextIndex = queue[..<currentIndex].filter { $0.id != trackID }.count
            queue.removeAll { $0.id == trackID }
            let autoplay = wantsPlaying
            if nextIndex < queue.count {
                await start(at: nextIndex, autoplay: autoplay)
            } else if repeatMode == .all, !queue.isEmpty {
                await start(at: 0, autoplay: autoplay)
            } else {
                stop()
            }
        } else {
            queue.removeAll { $0.id == trackID }
            self.currentIndex = queue.firstIndex { $0.slot == playing.slot }
            await rebuildUpcoming()?.value
        }
    }

    /// Библиотека изменилась (обложка, правка метаданных): очередь и «Сейчас играет» берут свежие данные треков.
    /// Звук не трогается; экран блокировки получает новую картинку сразу, а не при следующем запуске.
    public func refresh(tracks: [LibraryTrack]) {
        guard !queue.isEmpty || !originalOrder.isEmpty else { return }
        var needed = Set<String>()
        needed.reserveCapacity(queue.count)
        for entry in queue {
            if let id = entry.track?.id { needed.insert(id) }
        }
        for entry in originalOrder {
            if let id = entry.track?.id { needed.insert(id) }
        }
        guard !needed.isEmpty else { return }
        var fresh: [String: LibraryTrack] = [:]
        fresh.reserveCapacity(needed.count)
        for track in tracks where needed.contains(track.id) {
            fresh[track.id] = track
        }
        let before = nowPlaying
        let newQueue = queue.map { $0.refreshed(with: fresh) }
        if newQueue != queue { queue = newQueue }
        let newOriginal = originalOrder.map { $0.refreshed(with: fresh) }
        if newOriginal != originalOrder { originalOrder = newOriginal }
        guard nowPlaying != before else { return }
        publishedKey = nil
        publishNowPlaying()
    }

    /// Насколько длительность новой записи может отличаться от прежней, чтобы позиция ещё переносилась, с.
    public nonisolated static let audioSwapTolerance: Double = 2

    /// Где продолжить после замены звука: длительности близки (разница не больше `audioSwapTolerance`) — с той же
    /// секунды, но не дальше конца новой записи; разошлись или неизвестны — с начала: у другой по длине версии
    /// позиции не соответствуют друг другу.
    public nonisolated static func positionAfterSwap(_ position: Double, oldDuration: Double?,
                                                     newDuration: Double?) -> Double {
        guard position.isFinite, position > 0, let oldDuration, let newDuration, oldDuration > 0, newDuration > 0,
              abs(newDuration - oldDuration) <= audioSwapTolerance else { return 0 }
        return min(position, newDuration)
    }

    /// «Скачать из другого источника…»: у трека `fresh.id` теперь другой файл (тот же id; длительность, громкость
    /// и источник — нового). Все места очереди с ним — прошлые, текущее, следующие и исходный порядок перемешанного —
    /// указывают на новый файл (места `slot` те же). Плеер держит старый файл — переключается:
    /// - играет (или стоит на паузе) он — звук с новой записи с той же секунды (`positionAfterSwap`: длительности
    ///   разошлись больше чем на 2 с — с 0:00); игра остаётся игрой, пауза — паузой; короткий перезапуск, как при
    ///   перемотке (стык без паузы внутри одного трека движок не умеет);
    /// - стоит следующим в движке или в AVQueuePlayer — следующие собираются заново, текущий звучит дальше;
    /// - сессия прошлого запуска ещё не собрана — меняется только её секунда.
    /// Возвращается, когда старый файл плееру больше не нужен: его можно удалять (`LibraryStore.audioSwaps`).
    /// Снимок сессии после этого пишется сразу (`sessionMark`).
    public func replaceAudio(with fresh: LibraryTrack, previousDurationMs: Int) async {
        func swapped(_ entry: QueueEntry) -> QueueEntry {
            guard case .track(let old) = entry.content, old.id == fresh.id else { return entry }
            return QueueEntry(.track(fresh), slot: entry.slot)
        }
        originalOrder = originalOrder.map(swapped)
        guard stream == nil, queue.contains(where: { $0.track?.id == fresh.id }) else { return }
        if restoredPosition == nil { sync() }    // AVQueuePlayer мог уже перейти на следующий
        queue = queue.map(swapped)
        audioSwapCount += 1
        defer {
            publishedKey = nil                   // длительность и, может быть, секунда — новые
            sync()
        }
        guard let index = currentIndex, queue.indices.contains(index) else { return }
        let oldDuration = previousDurationMs > 0 ? Double(previousDurationMs) / 1_000 : nil
        let newDuration = fresh.durationMs > 0 ? Double(fresh.durationMs) / 1_000 : nil
        let isCurrent = queue[index].track?.id == fresh.id
        if let restored = restoredPosition {
            // Сессия прошлого запуска: ничего не открыто — «Играть» соберёт новый файл с этой секунды.
            guard isCurrent else { return }
            let position = Self.positionAfterSwap(restored, oldDuration: oldDuration, newDuration: newDuration)
            restoredPosition = position
            elapsedSeconds = position
            startPosition = position
            return
        }
        if isStarting {
            // Первый элемент ещё собирается: заново, уже с нового файла (следующие — тоже из обновлённой очереди).
            let position = isCurrent
                ? Self.positionAfterSwap(startPosition, oldDuration: oldDuration, newDuration: newDuration)
                : startPosition
            await start(at: index, autoplay: wantsPlaying, from: position, resumes: !isCurrent)
            return
        }
        if isCurrent {
            let loaded = onEngine ? currentToken != nil : player.currentItem != nil
            // Доиграло или упало: держать нечего, `resume` начнёт заново уже с нового файла.
            guard loaded else { return }
            let position = Self.positionAfterSwap(max(0, elapsedSeconds), oldDuration: oldDuration,
                                                  newDuration: newDuration)
            await start(at: index, autoplay: wantsPlaying, from: position, resumes: false)
            return
        }
        // Не текущий: держат ли его следующие (движок — до `upcomingCount` за текущим, AVQueuePlayer — вся очередь
        // после текущего, пока не поток). Держат — следующие заново, текущий звучит дальше.
        let ahead = onEngine ? upcomingIndices(after: index) : Array(queue.indices.dropFirst(index + 1))
        guard ahead.contains(where: { queue[$0].track?.id == fresh.id }) else { return }
        await rebuildUpcoming()?.value
    }

    /// Ничего не звучит и не собирается: очередь пуста, доиграла, упала или остановлена. Тогда «следующим» и «в конец»
    /// сразу играют поставленное. На своём движке (план 10b) — ещё и в движке ничего не стоит.
    public var isIdle: Bool {
        !isStarting && player.currentItem == nil && currentToken == nil && restoredPosition == nil
    }

    /// Конец очереди зазвучал (радио, план 14): ключ последнего элемента — его место (slot), у потока прослушки — id, —
    /// когда он уже звучит (позиция пошла: не сборка и не тишина после конца). nil — играет не последний, включён
    /// повтор или последний упал. Последний поток очереди не собрался (ссылки нет), а перед ним звучит трек — конец
    /// очереди он: ключ — того потока. Наблюдаемое: приложение следит через `Observations`.
    public var lastEntryKey: String? {
        // Сессия прошлого запуска ещё не заиграла: добор радио — когда её продолжат, а не при запуске.
        guard repeatMode == .off, restoredPosition == nil else { return nil }
        let key: String
        if let stream {
            guard failure?.trackID != stream.id else { return nil }
            key = stream.id
        } else {
            guard let currentIndex, let last = queue.last, queue.indices.contains(currentIndex) else { return nil }
            let lastFailed = failure?.trackID == last.id
            switch queue.count - 1 - currentIndex {
            case 0 where !lastFailed:
                key = last.slot.uuidString
            case 1 where lastFailed && queue[currentIndex].id != last.id:
                key = last.slot.uuidString
            default:
                return nil
            }
        }
        // Позиция читается последней: пока играет не последний, частые тики времени ключ не будят.
        return elapsedSeconds > 0 ? key : nil
    }

    /// «Играть следующим» (план 16, решение 12): сразу за текущим в порядке игры (несколько подряд — последний ближе,
    /// как в Apple Music). Перемешано — и в исходном порядке сразу за текущим: выключат перемешивание — он всё равно
    /// следующий. Повтор одного не трогается: поставленный играет после «вперёд» или когда повтор выключат.
    /// Ничего не играет — играет он. Тот же трек дважды можно.
    public func playNext(_ content: QueueEntry.Content) async {
        await insert([QueueEntry(content)], next: true)
    }

    /// «В конец очереди»: в конец и порядка игры, и исходного. Ничего не играет — играет он.
    public func enqueue(_ content: QueueEntry.Content) async {
        await insert([QueueEntry(content)], next: false)
    }

    /// Радио (план 14): несколько элементов в конец одним разом — одна пересборка следующих, порядок сохраняется.
    /// Ничего не играет — играет первый. Играет поток прослушки — он становится первым элементом. Возвращает места
    /// поставленных по порядку.
    @discardableResult
    public func enqueue(contentsOf contents: [QueueEntry.Content]) async -> [UUID] {
        let entries = contents.map { QueueEntry($0) }
        await insert(entries, next: false)
        return entries.map(\.slot)
    }

    /// Радио включили на том, что играет (план 14): текущий звучит дальше с той же секунды, всё после него в порядке
    /// игры — contents (пусто — ничего). Перемешано — исходный порядок тоже: сыгранные и текущий остаются, следом —
    /// новые. Играет поток прослушки — он становится первым элементом. Ничего не играет — играют новые.
    /// Возвращает места новых по порядку.
    @discardableResult
    public func replaceUpcoming(with contents: [QueueEntry.Content]) async -> [UUID] {
        let entries = contents.map { QueueEntry($0) }
        if isIdle {
            if !entries.isEmpty { await startQueue(entries, autoplay: true) }
            return entries.map(\.slot)
        }
        if await adoptListenedStream(then: entries) { return entries.map(\.slot) }
        guard let currentIndex, queue.indices.contains(currentIndex) else { return [] }
        let kept = Array(queue[...currentIndex])
        let keptSlots = Set(kept.map(\.slot))
        queue = kept + entries
        originalOrder = originalOrder.filter { keptSlots.contains($0.slot) } + entries
        await rebuildUpcoming()?.value
        return entries.map(\.slot)
    }

    private func insert(_ entries: [QueueEntry], next: Bool) async {
        guard !entries.isEmpty else { return }
        if isIdle {
            await startQueue(entries, autoplay: true)
            return
        }
        if await adoptListenedStream(then: entries) { return }
        guard let currentIndex, queue.indices.contains(currentIndex) else { return }
        let playing = queue[currentIndex]
        if next {
            queue.insert(contentsOf: entries, at: currentIndex + 1)
            let original = originalOrder.firstIndex { $0.slot == playing.slot }.map { $0 + 1 } ?? originalOrder.count
            originalOrder.insert(contentsOf: entries, at: original)
        } else {
            queue.append(contentsOf: entries)
            originalOrder.append(contentsOf: entries)
        }
        await rebuildUpcoming()?.value
    }

    /// Играет поток прослушки: он становится первым элементом очереди и звучит дальше с той же секунды — вызывающий
    /// ставит своё за ним (false). Ещё проверяется — очередь собирается заново с него и following (ссылка у кэша:
    /// второй раз быстро) — true: вставлять больше нечего. Потока нет — false.
    private func adoptListenedStream(then following: [QueueEntry]) async -> Bool {
        guard let stream else { return false }
        let first = QueueEntry(.stream(StreamRequest(stream)))
        guard let playing = streamPlayerItem, player.currentItem === playing else {
            await startQueue([first] + following, autoplay: wantsPlaying)
            return true
        }
        if stream.durationIsExact, let seconds = stream.durationSeconds { exactDurations[first.slot] = seconds }
        if streamHasMix { mixedStreamSlots.insert(first.slot) }
        self.stream = nil
        streamPlayerItem = nil
        queue = [first]
        originalOrder = [first]
        itemIndex = [ObjectIdentifier(playing): 0]
        currentIndex = 0
        applyEndAction()
        return false
    }

    /// Новая очередь из entries: поставленное, когда ничего не играло; поток прослушки и поставленное.
    private func startQueue(_ entries: [QueueEntry], autoplay: Bool) async {
        stream = nil
        streamPlayerItem = nil
        queue = entries
        originalOrder = entries
        exactDurations = [:]
        mixedStreamSlots = []
        failure = nil
        applyEndAction()
        await start(at: 0, autoplay: autoplay)
    }

    /// Играть поток вместо очереди: очередь пустеет, `current` == nil, громкость 0 дБ (AVAudioMix — только фабрика эквалайзера).
    /// Ссылка проверяется до вставки в плеер (`isPlayable`, не дольше `streamReadyTimeout`): не играет или не ответила
    /// вовремя — `failure` с причиной по-русски. Отмена вызывающей задачи — не ошибка: поток просто не играет.
    public func playStream(_ item: StreamItem) async {
        restoredPosition = nil
        // План 19: у потока есть Opus и хранилище — он играет свой движок, очередью из одного элемента (решение 15):
        // эквалайзер и стык как у файлов, ссылка уже добыта — второго resolve нет.
        if let bytes = item.bytes, byteStore != nil, local != nil, useLocalEngine {
            let entry = QueueEntry(.stream(StreamRequest(item)))
            knownLinks[entry.id] = StreamLink(url: item.url, durationSeconds: item.durationSeconds, bytes: bytes)
            await startQueue([entry], autoplay: true)
            return
        }
        let token = nextGeneration()
        stopEngine()
        releaser.retire(player.items())
        player.pause()
        player.removeAllItems()
        itemIndex = [:]
        queue = []
        originalOrder = []
        currentIndex = nil
        stream = item
        applyEndAction()
        streamPlayerItem = nil
        failure = nil
        elapsedSeconds = 0
        wantsPlaying = true
        isStarting = true
        isPlaying = true
        sync()                       // экран блокировки сразу показывает, что ищем
        fetchArtwork(item.artworkURL)
        // Cookie не отправляем: пустой список вместо общего хранилища приложения.
        let asset = AVURLAsset(url: item.url, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
        loadingStreamAsset = asset
        let readiness = await readiness(of: asset)
        guard token == generation else { return }   // новый play, playStream или стоп: этот поток уже брошен
        loadingStreamAsset = nil
        isStarting = false
        let problem: PlayerError?
        switch readiness {
        case .playable: problem = nil
        case .notPlayable: problem = .streamFailed(id: item.id, network: false)
        case .failed(let error): problem = .stream(id: item.id, error: error)
        case .timedOut: problem = .streamFailed(id: item.id, network: true)
        case .cancelled:
            // Вызывающий передумал (тап по другой строке): не ошибка, поток остаётся на паузе.
            wantsPlaying = false
            sync()
            return
        }
        if let problem {
            failure = problem
            wantsPlaying = false
            sync()
            return
        }
        let playerItem = AVPlayerItem(asset: asset)
        if item.durationIsExact, let seconds = item.durationSeconds, seconds > 0 {
            // AVPlayer у itag 140 считает длительность ~2× настоящей: конец потока — по точной длительности YouTube.
            playerItem.forwardPlaybackEndTime = CMTime(seconds: seconds, preferredTimescale: 1_000)
        }
        guard let hasMix = await attachStreamMix(playerItem, asset: asset, id: item.id, token: token) else { return }
        streamPlayerItem = playerItem
        streamHasMix = hasMix
        player.insert(playerItem, after: nil)
        if wantsPlaying {
            sessionActivator()
            player.play()
        }
        sync()
    }

    public func togglePlayPause() {
        isPlaying ? pause() : resume()
    }

    public func pause() {
        if onEngine {
            sync()                   // позиция на момент нажатия
            wantsPlaying = false
            command { await $0.pause() }
            sync()
            return
        }
        wantsPlaying = false
        player.pause()
        sync()
    }

    public func resume() {
        guard currentIndex != nil || stream != nil else { return }
        if let position = restoredPosition, let index = currentIndex {
            // Сессия прошлого запуска: текущий собирается с сохранённой секунды и играет — аудиосессия только сейчас.
            // Пауза до сборки — соберётся на паузе (намерение читается, когда задача пошла).
            restoredPosition = nil
            wantsPlaying = true
            isStarting = true
            isPlaying = true
            Task { await start(at: index, autoplay: wantsPlaying, from: position) }
            return
        }
        wantsPlaying = true
        if isStarting {
            // Первый элемент ещё грузится: `start` или `playStream` сам запустит игру.
            isPlaying = true
            return
        }
        if onEngine {
            if currentToken == nil, let currentIndex {
                // Очередь доиграла или упала: начать заново с текущего.
                Task { await start(at: currentIndex) }
            } else {
                command { await $0.resume() }
                sync()
            }
            return
        }
        if player.currentItem == nil {
            // Очередь (или поток) доиграла или упала: начать заново.
            if let stream {
                Task { await playStream(stream) }
            } else if let currentIndex {
                Task { await start(at: currentIndex) }
            }
            return
        }
        sessionActivator()
        player.play()
        sync()
    }

    /// Следующий трек; с последнего — первый, если повтор всего. При повторе одного «вперёд» всё же идёт дальше.
    public func next() {
        guard let currentIndex else { return }
        if onEngine {
            let target = currentIndex + 1 < queue.count ? currentIndex + 1 : (repeatMode == .all ? 0 : nil)
            guard let target, queue.indices.contains(target) else { return }
            // Экран сразу показывает следующий; движок перестраивается в `start`.
            self.currentIndex = target
            elapsedSeconds = 0
            startPosition = 0
            isStarting = true
            Task { await start(at: target) }
            return
        }
        if currentIndex + 1 < queue.count {
            if player.items().count > 1 {
                let previous = player.currentItem
                player.advanceToNextItem()
                releaser.retire(previous.map { [$0] } ?? [])
                sync()
            } else {
                Task { await start(at: currentIndex + 1) }
            }
        } else if repeatMode == .all, !queue.isEmpty {
            Task { await start(at: 0) }
        }
    }

    /// Больше 3 с от начала — в начало трека, иначе — предыдущий трек. У потока — в начало.
    public func previous() async {
        guard let currentIndex else {
            if stream != nil { await seek(to: 0) }
            return
        }
        if elapsedSeconds > 3 || currentIndex == 0 {
            await seek(to: 0)
        } else {
            await start(at: currentIndex - 1)
        }
    }

    public func seek(to seconds: Double) async {
        if restoredPosition != nil {
            // Сессия прошлого запуска ещё не собрана: запомнить секунду, «Играть» начнёт с неё.
            let target = seconds.isFinite ? max(0, seconds) : 0
            restoredPosition = target
            elapsedSeconds = target
            startPosition = target
            publishedKey = nil
            sync()
            seekCount += 1
            return
        }
        if onEngine {
            elapsedSeconds = max(0, seconds)
            let task = command { await $0.seek(to: seconds) }
            await task.value
            publishedKey = nil
            sync()
            seekCount += 1
            return
        }
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        publishedKey = nil   // перемотка меняет elapsed: экран блокировки должен получить новую точку отсчёта
        sync()
        seekCount += 1
    }

    // MARK: - Внутреннее

    /// Эквалайзер включили или выключили (фабрика теперь отвечает иначе): текущий трек собирается заново с той же
    /// позиции, следующие — следом, пауза остаётся паузой, аудиосессия на паузе не активируется (M9).
    /// Поток не пересобирается никогда (I1): новый элемент пошёл бы в сеть по той же ссылке googlevideo (403 после
    /// смены сети, повторная буферизация, неточный seek). Его микс решён при сборке: есть tap — эквалайзер
    /// управляет им публикацией (выключенный — тождество), нет — новый ответ фабрики подействует со следующего.
    /// Ничего не играет (доиграло или упало) — нечего пересобирать: `resume` и так соберёт элементы заново.
    @discardableResult
    public func reloadAudioMix() async -> AudioMixReload {
        if stream != nil {
            guard streamPlayerItem != nil else { return isStarting ? .rebuilt : .idle }   // ещё проверяется: возьмёт новый ответ
            return .streamKept(hasMix: streamHasMix)
        }
        if onEngine {
            // Свой движок: эквалайзер включается и выключается внутри обработки элемента — пересобирать нечего.
            return isStarting || currentToken != nil ? .live : .idle
        }
        if isStarting {
            // Первый элемент ещё собирается: заново с того же трека и той же позиции, уже с новой фабрикой.
            guard let currentIndex, queue.indices.contains(currentIndex) else { return .idle }
            await start(at: currentIndex, autoplay: wantsPlaying, from: startPosition)
            return .rebuilt
        }
        sync()                       // AVQueuePlayer мог уже перейти на следующий элемент
        guard let item = player.currentItem, let index = itemIndex[ObjectIdentifier(item)],
              queue.indices.contains(index) else { return .idle }
        if queue[index].isStream {
            // Поток очереди, как и поток прослушки, не пересобирается; треки за ним — заново, с новым ответом фабрики.
            let slot = queue[index].slot
            await rebuildUpcoming()?.value
            return .streamKept(hasMix: mixedStreamSlots.contains(slot))
        }
        let t = player.currentTime().seconds
        await start(at: index, autoplay: wantsPlaying, from: t.isFinite ? max(0, t) : 0)
        return .rebuilt
    }

    /// Пересобрать очередь AVQueuePlayer с позиции index: первый играбельный элемент сразу играет, остальные дописываются следом.
    /// Битый трек пропускается с `failure`; если играбельных не осталось — остановка. autoplay: false — собрать на паузе.
    /// position — с какой секунды играть трек index (пересборка при смене эквалайзера); у пропущенного битого — с нуля.
    /// resumes — 0 у подкаста значит «с места, где остановились» (`resumeOffset`); false — ровно с position (замена
    /// звука: у новой записи прежнее продолжение не соответствует).
    private func start(at index: Int, autoplay: Bool = true, from position: Double = 0, resumes: Bool = true) async {
        restoredPosition = nil                   // сессия прошлого запуска собирается (или её сменили)
        var position = position
        if resumes, position == 0, queue.indices.contains(index), case .track(let track) = queue[index].content,
           let offset = resumeOffset?(track), offset.isFinite, offset > 0 {
            position = offset                    // план 26: подкаст — с места, где остановились
        }
        // Бэкенд сохранённых треков решается здесь (переключатель действует со следующего старта).
        // Поток очереди (план 16) — всегда AVQueuePlayer, движку достаются только треки.
        // План 19: поток очереди — на движке, если есть хранилище байтов (Opus решит `prepareStream`).
        let isStream = queue.indices.contains(index) && queue[index].isStream
        let engine = local != nil && useLocalEngine && (!isStream || byteStore != nil)
        if !engine { stopEngine() }              // очередь уходит на AVQueuePlayer: движок, если играл, — стоп
        engineActive = engine
        if onEngine {
            await startOnEngine(at: index, autoplay: autoplay, from: position)
            return
        }
        await startOnQueuePlayer(at: index, autoplay: autoplay, from: position)
    }

    /// Очередь на AVQueuePlayer с index (до плана 19 — тело `start`).
    private func startOnQueuePlayer(at index: Int, autoplay: Bool, from position: Double,
                                    firstStreamItem: AVPlayerItem? = nil) async {
        let token = nextGeneration()
        releaser.retire(player.items())
        player.pause()
        player.removeAllItems()
        itemIndex = [:]
        currentIndex = index
        elapsedSeconds = position
        startPosition = position
        wantsPlaying = autoplay
        isStarting = true
        isPlaying = autoplay
        var next = index
        var first: AVPlayerItem?
        while next < queue.count {
            do {
                let entry = queue[next]
                if next == index, let firstStreamItem {
                    first = firstStreamItem
                } else {
                    first = try await makeItem(entry)
                }
                break
            } catch {
                guard token == generation else { return }
                failure = error as? PlayerError ?? .unplayable(trackID: queue[next].id)
                next += 1
            }
        }
        guard token == generation else { return }
        guard let first else {
            // Играть нечего: остаёмся на последнем проваленном треке, чтобы UI показал, какой именно.
            isStarting = false
            currentIndex = queue.count - 1
            wantsPlaying = false
            applyPendingStreamRoutingChange()
            sync()
            return
        }
        currentIndex = next
        itemIndex[ObjectIdentifier(first)] = next
        player.insert(first, after: nil)
        if position > 0, next == index {
            // До play: звук сразу с позиции, а не с начала трека. Пока ждём, isStarting держит намерение.
            _ = await player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                                  toleranceBefore: .zero, toleranceAfter: .zero)
            guard token == generation else { return }
            publishedKey = nil       // экран блокировки — с новой точки отсчёта
        } else {
            elapsedSeconds = 0
        }
        isStarting = false
        applyPendingStreamRoutingChange()
        if wantsPlaying {
            sessionActivator()       // на паузе (пересборка при смене эквалайзера) сессию не трогаем: чужой звук играет
            player.play()
        }
        sync()
        await appendUpcoming(after: next, token: token)
    }

    /// Дописать в AVQueuePlayer элементы очереди после index. Любая перестройка (новый generation) обрывает дописывание.
    /// Поток дописывается, только когда он следующий за тем, что звучит: ссылка добывается, когда до него дошла
    /// очередь (план 16); дальше — `sync()` продолжит с него.
    private func appendUpcoming(after index: Int, token: Int) async {
        var i = index + 1
        while token == generation, i < queue.count {
            let entry = queue[i]
            if entry.isStream, let playing = currentIndex, i > playing + 1 {
                appendResumesAt = i
                return
            }
            if case .stream(let request) = entry.content,
               streamLinks?.deferUntilStart(request) == true, player.currentItem != nil {
                streamDeferredUntilStart = entry.slot
                return
            }
            do {
                let item = try await makeItem(entry, ahead: player.currentItem != nil)
                guard token == generation else { return }
                itemIndex[ObjectIdentifier(item)] = i
                player.insert(item, after: nil)
                // Пока добывалась ссылка, прежний элемент доиграл: поставленный стал текущим — играть, если хотели.
                if player.currentItem === item, wantsPlaying {
                    player.play()
                    sync()
                }
            } catch {
                guard token == generation else { return }
                if entry.isStream, player.currentItem != nil, streamLinks?.retryAtStart() == true {
                    streamDeferredUntilStart = entry.slot
                    return
                }
                failure = error as? PlayerError ?? .unplayable(trackID: entry.id)
            }
            i += 1
        }
    }

    /// Очередь переставлена (перемешивание, удаление): текущий элемент AVQueuePlayer играет дальше,
    /// следующие собираются заново по новому порядку. Всё, на что смотрят `sync()` и `next()`, меняется сразу:
    /// старые следующие элементы убраны, itemIndex указывает на новый currentIndex. Асинхронно только дописывание —
    /// его задача возвращается, чтобы её можно было дождаться. Пока первый элемент ещё грузится, сборка начинается
    /// заново с того же трека — позиция и так нулевая.
    @discardableResult
    private func rebuildUpcoming() -> Task<Void, Never>? {
        guard let currentIndex else { return nil }
        let token = nextGeneration()             // недособранный start и прежнее дописывание уже ничего не вставят
        if isStarting {
            return Task {
                guard token == generation, let index = self.currentIndex else { return }
                await start(at: index, autoplay: wantsPlaying, from: startPosition)
            }
        }
        if onEngine {
            guard let currentToken else {
                // Ничего не играет (доиграло или упало): `resume` начнёт с currentIndex.
                tokenIndex = [:]
                return nil
            }
            // Индексы очереди сдвинулись: у следующих — новые токены.
            for t in upcomingTokens { tokenIndex[t] = nil }
            tokenIndex[currentToken] = currentIndex
            upcomingTokens = []
            return refillUpcoming()
        }
        guard let playing = player.currentItem, itemIndex[ObjectIdentifier(playing)] != nil else {
            // Ничего не играет (доиграло или упало): `resume` начнёт с currentIndex.
            itemIndex = [:]
            return nil
        }
        let dropped = player.items().filter { $0 !== playing }
        for item in dropped { player.remove(item) }
        releaser.retire(dropped)
        itemIndex = [ObjectIdentifier(playing): currentIndex]
        return Task { await appendUpcoming(after: currentIndex, token: token) }
    }

    /// Новые настройки источников действуют на будущие позиции; текущий поток сохраняет клиента и ссылку.
    public func streamRoutingChanged() {
        streamPreparationRevision += 1
        prefetchedSlot = nil
        if isStarting {
            streamRoutingChangePending = true
            return
        }
        streamRoutingChangePending = false
        sync()
        let currentSlot = currentEntry?.slot
        guard queue.contains(where: { $0.isStream && $0.slot != currentSlot }) else { return }
        let obsolete = prepared.filter { $0.key != currentSlot }
        for slot in obsolete.keys {
            prepared[slot] = nil
            preparedFromYouTubeCache.remove(slot)
        }
        let rebuild = rebuildUpcoming()
        if !obsolete.isEmpty {
            Task {
                await rebuild?.value
                for track in obsolete.values { track.close() }
            }
        }
    }

    private func applyPendingStreamRoutingChange() {
        if streamRoutingChangePending { streamRoutingChanged() }
    }

    /// Остановка без очереди: играть нечего, экран блокировки пуст.
    private func stop() {
        restoredPosition = nil
        nextGeneration()
        stopEngine()
        releaser.retire(player.items())
        player.pause()
        player.removeAllItems()
        itemIndex = [:]
        currentIndex = nil
        elapsedSeconds = 0
        wantsPlaying = false
        isStarting = false
        sync()
    }

    /// Новое поколение (start, playStream, перестройка, стоп): прежние сборки устаревают и ничего не вставят,
    /// поток, чья готовность ещё проверяется, бросает загрузку.
    @discardableResult
    private func nextGeneration() -> Int {
        generation += 1
        appendResumesAt = nil
        streamDeferredUntilStart = nil
        loadingStreamAsset?.cancelLoading()
        loadingStreamAsset = nil
        return generation
    }

    private enum StreamReadiness: Sendable {
        case playable, notPlayable, failed(any Error), timedOut, cancelled

        var isPlayable: Bool { if case .playable = self { true } else { false } }
    }

    /// Играбелен ли поток — не дольше `streamReadyTimeout`. Дедлайн или отмена бросают загрузку ассета:
    /// `load` сам на отмену задачи не отвечает и висел бы до таймаута AVFoundation.
    private func readiness(of asset: AVURLAsset) async -> StreamReadiness {
        let timeout = streamReadyTimeout
        return await withTaskGroup(of: StreamReadiness.self) { group in
            group.addTask {
                do {
                    return try await asset.load(.isPlayable) ? .playable : .notPlayable
                } catch {
                    return Task.isCancelled || error is CancellationError ? .cancelled : .failed(error)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                } catch {
                    return .cancelled
                }
            }
            let first = await group.next() ?? .cancelled
            switch first {
            case .timedOut, .cancelled: asset.cancelLoading()
            case .playable, .notPlayable, .failed: break
            }
            group.cancelAll()
            return first
        }
    }

    /// Держать ли элемент в конце (повтор одного, повтор потока) или переходить к следующему.
    private func applyEndAction() {
        let holds = repeatMode == .one || (stream != nil && repeatMode != .off)
        player.actionAtItemEnd = holds ? .none : .advance
    }

    /// Элемент доиграл: повтор одного (и повтор потока) — заново с нуля; повтор всего после последнего — с первого.
    func itemDidPlayToEnd(_ item: AVPlayerItem?) {
        guard let item else { return }
        releaser.retire([item])                  // при повторе элемент остаётся в очереди — TapReleaser его не тронет
        if item === streamPlayerItem {
            if repeatMode != .off {
                replayCurrentItem()
            } else {
                // Поток доиграл: стоп, а не «играет» без звука (экран и экран блокировки — на паузе).
                wantsPlaying = false
                player.pause()
                sync()
            }
            return
        }
        guard let index = itemIndex[ObjectIdentifier(item)] else { return }
        if repeatMode != .one, startDeferredStream(after: index) { return }
        switch repeatMode {
        case .one where player.currentItem === item:
            replayCurrentItem()
        case .all where index == queue.count - 1:
            Task { await start(at: 0) }
        default:
            break
        }
    }

    private func startDeferredStream(after index: Int) -> Bool {
        guard wantsPlaying, index + 1 < queue.count, queue[index + 1].slot == streamDeferredUntilStart else {
            return false
        }
        streamDeferredUntilStart = nil
        let token = generation
        Task {
            guard token == generation else { return }
            await start(at: index + 1)
        }
        return true
    }

    private func replayCurrentItem() {
        Task {
            await player.seek(to: .zero)
            if wantsPlaying { player.play() }
            publishedKey = nil
            sync()
        }
    }

    /// Для тестов: id треков в AVQueuePlayer по порядку и текущий элемент.
    var playerQueueIDs: [String] {
        player.items().compactMap { item in
            itemIndex[ObjectIdentifier(item)].flatMap { queue.indices.contains($0) ? queue[$0].id : nil }
        }
    }

    var currentPlayerItem: AVPlayerItem? { player.currentItem }
    /// Для тестов: файлы элементов AVQueuePlayer по порядку.
    var playerItemURLs: [URL] { player.items().compactMap { ($0.asset as? AVURLAsset)?.url } }
    /// План 26, для тестов: скорость AVQueuePlayer сейчас и для `play()`.
    var queuePlayerRates: (rate: Float, defaultRate: Float) { (player.rate, player.defaultRate) }

    /// Элемент очереди: трек — файлом, поток — по ссылке (`makeStreamItem`).
    func makeItem(_ entry: QueueEntry, ahead: Bool = false) async throws -> AVPlayerItem {
        switch entry.content {
        case .track(let track): return try await makeItem(track)
        case .stream(let request): return try await makeStreamItem(request, slot: entry.slot, ahead: ahead)
        }
    }

    /// Поток очереди: ссылка у `streamLinks` (кэш пре-резолва), проверка — как у `playStream`. Ссылка из кэша
    /// не заиграла — забыть и добыть заново, один раз (как `Listening`). Звук — фабрикой потока (эквалайзер).
    private func makeStreamItem(_ request: StreamRequest, slot: UUID, resolved: StreamLink? = nil,
                                ahead: Bool = false) async throws -> AVPlayerItem {
        let token = generation
        guard let links = streamLinks else { throw PlayerError.streamFailed(id: request.id, network: false) }
        var link: StreamLink
        if let resolved { link = resolved } else { link = try await Self.resolve(request, links, ahead: ahead) }
        var asset = Self.streamAsset(link.url)
        var ready = await readiness(of: asset)
        if link.fromCache, !ready.isPlayable {
            links.forget(request)
            link = try await Self.resolve(request, links, ahead: ahead)
            asset = Self.streamAsset(link.url)
            ready = await readiness(of: asset)
        }
        switch ready {
        case .playable: break
        case .notPlayable, .cancelled: throw PlayerError.streamFailed(id: request.id, network: false)
        case .failed(let error): throw PlayerError.stream(id: request.id, error: error)
        case .timedOut: throw PlayerError.streamFailed(id: request.id, network: true)
        }
        let item = AVPlayerItem(asset: asset)
        if let seconds = link.durationSeconds, seconds > 0 {
            // Как у прослушки: AVPlayer у itag 140 считает длительность ~2× настоящей — конец по точной.
            item.forwardPlaybackEndTime = CMTime(seconds: seconds, preferredTimescale: 1_000)
            exactDurations[slot] = seconds
        }
        // Тот же путь, что у прослушки: фабрика потока, только если микс нужен (`wantsAudioMix`), дорожка —
        // не дольше `streamReadyTimeout`, пик потока неизвестен. nil — сборку обогнала новая: элемент бросит вызывающий.
        if await attachStreamMix(item, asset: asset, id: request.id, token: token) == true {
            mixedStreamSlots.insert(slot)
        }
        return item
    }

    /// Ссылка у приложения; его ошибка — как есть (`PlayerError`), чужая — по виду (сеть или сам поток).
    private static func resolve(_ request: StreamRequest, _ links: StreamLinks, ahead: Bool = false) async throws -> StreamLink {
        do {
            if ahead, let resolveAhead = links.resolveAhead { return try await resolveAhead(request) }
            return try await links.resolve(request)
        } catch let error as PlayerError {
            throw error
        } catch {
            throw PlayerError.stream(id: request.id, error: error)
        }
    }

    /// Ассет потока без cookie (как у `playStream`).
    private static func streamAsset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
    }

    /// Собрать AVPlayerItem; ошибки не глотаем: нет файла или дорожки — `PlayerError`.
    func makeItem(_ track: LibraryTrack) async throws -> AVPlayerItem {
        if let itemHook { await itemHook(track.id) }
        let url = paths.url(forRelativePath: track.fileRelativePath)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw PlayerError.missingFile(trackID: track.id)
        }
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain    // план 26: скорость подкаста без смены тона (речь)
        let effectiveGainDB = loudnessNormalization.gainDB(for: track.gainDB)
        let volume = Self.volume(forGainDB: effectiveGainDB)
        // Микс фабрики не нужен (эквалайзер выключен) — дорожки грузим, только если громкость < 1 (M10).
        let factory = wantsAudioMix?() ?? true ? audioMix : nil
        guard factory != nil || volume < 1 else { return item }
        let audio: AVAssetTrack?
        do {
            audio = try await asset.loadTracks(withMediaType: .audio).first
        } catch {
            throw PlayerError.unplayable(trackID: track.id)
        }
        guard let audio else { throw PlayerError.unplayable(trackID: track.id) }
        if let factory {
            do {
                // nil — эквалайзер выключен: элемент без tap, громкость как без эквалайзера (склейка цела).
                if let mix = try factory(audio, effectiveGainDB, track.peakDB, track.id) {
                    item.audioMix = mix
                    return item
                }
            } catch {
                // Эквалайзер не встал: громкость по-старому, честная строка в журнале (§5 Example E).
                DebugLog.append("eq: \(error) track \(track.id)", paths: paths)
            }
        }
        if volume < 1 {
            let parameters = AVMutableAudioMixInputParameters(track: audio)
            parameters.setVolume(volume, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            item.audioMix = mix
        }
        return item
    }

    /// Микс эквалайзера для элемента потока (фабрика потока; nil у фабрики — поток без tap). Дорожка грузится, только если
    /// микс нужен, и не дольше `streamReadyTimeout` (M10). Возвращает, есть ли у элемента микс;
    /// nil — сборку обогнала новая (play, playStream, стоп): элемент брошен.
    private func attachStreamMix(_ playerItem: AVPlayerItem, asset: AVAsset, id: String, token: Int) async -> Bool? {
        guard let streamAudioMix, wantsAudioMix?() ?? true else { return false }
        let audio = await firstAudioTrack(of: asset, timeout: streamReadyTimeout)
        guard token == generation else { return nil }
        guard let audio else {
            DebugLog.append("eq: у потока \(id) нет аудиодорожки (или не загрузилась вовремя)", paths: paths)
            return false
        }
        do {
            let mix = try streamAudioMix(audio, 0, nil, id)     // пик потока неизвестен
            playerItem.audioMix = mix
            return mix != nil
        } catch {
            DebugLog.append("eq: \(error) stream \(id)", paths: paths)
            return false
        }
    }

    /// AVAsset / AVAssetTrack через границу задачи: асинхронная загрузка AVFoundation потокобезопасна,
    /// загруженная дорожка неизменяема — только чтение.
    private struct Crossing<Value>: @unchecked Sendable { let value: Value }

    /// Первая аудиодорожка ассета не дольше timeout; нет или не успела — nil.
    private func firstAudioTrack(of asset: AVAsset, timeout: Duration) async -> AVAssetTrack? {
        let source = Crossing(value: asset)
        return await withTaskGroup(of: Crossing<AVAssetTrack?>.self) { group in
            group.addTask { Crossing(value: try? await source.value.loadTracks(withMediaType: .audio).first) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return Crossing(value: nil)
            }
            let first = await group.next()?.value ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Элемент очереди не смог играть (статус .failed или обрыв посреди трека): ошибка и переход к следующему.
    /// Поток: ошибка с причиной (сеть или сам поток) и остановка.
    private func itemFailed(_ item: AVPlayerItem?, error: Error?) {
        releaser.retire(player.items())          // отпускаются только те, кого через 1 с нет в очереди
        if let item, let streamItem = streamPlayerItem, item === streamItem, let stream {
            failure = .stream(id: stream.id, error: error ?? item.error)
            streamPlayerItem = nil
            player.removeAllItems()
            wantsPlaying = false
            sync()
            return
        }
        guard let item, let index = itemIndex[ObjectIdentifier(item)], queue.indices.contains(index) else { return }
        let entry = queue[index]
        failure = entry.isStream ? .stream(id: entry.id, error: error ?? item.error) : .unplayable(trackID: entry.id)
        itemIndex[ObjectIdentifier(item)] = nil
        if player.currentItem === item {
            if player.items().count > 1 {
                player.advanceToNextItem()
            } else {
                player.removeAllItems()
                if !startDeferredStream(after: index) { wantsPlaying = false }
            }
        } else {
            player.remove(item)
        }
        sync()
    }

    /// Снять состояние с AVQueuePlayer и обновить Now Playing, если сменился трек или пауза.
    func sync() {
        if onEngine {
            syncEngine()
            applyPlaybackRate()
            publishNowPlaying()
            return
        }
        if let item = player.currentItem, item.status == .failed { itemFailed(item, error: item.error) }
        if let item = player.currentItem, let index = itemIndex[ObjectIdentifier(item)] {
            currentIndex = index
            let t = player.currentTime().seconds
            elapsedSeconds = t.isFinite ? t : 0
        } else if let item = player.currentItem, item === streamPlayerItem {
            let t = player.currentTime().seconds
            elapsedSeconds = t.isFinite ? t : 0
        }
        // Очередь дошла до потока, перед которым дописывание остановилось: теперь он следующий — добыть ссылку.
        if let resume = appendResumesAt, let currentIndex, resume <= currentIndex + 1 {
            appendResumesAt = nil
            let token = generation
            Task { await appendUpcoming(after: resume - 1, token: token) }
        }
        applyPlaybackRate()
        isPlaying = isStarting ? wantsPlaying : (player.currentItem != nil && player.rate > 0)
        publishNowPlaying()
    }

    /// План 26: сменили скорость подкастов или вид записи — текущий играет с новой скоростью сразу.
    public func refreshPlaybackRate() {
        sync()
    }

    /// План 26: скорость элемента — от приложения (`rateFor`), в пределах узла; поток прослушки — 1.
    private func rate(of entry: QueueEntry?) -> Double {
        guard stream == nil, let entry, let rateFor else { return 1 }
        return SpeedStage.clamped(rateFor(entry))
    }

    /// План 26: скорость текущего — экрану, движку (узел TimePitch) или AVQueuePlayer (`defaultRate` — для `play()`,
    /// `rate` — если уже играет). Старт на движке отдаёт скорость сам (`play(rate:)`), здесь — стык и смена скорости.
    private func applyPlaybackRate() {
        let target = rate(of: currentEntry)
        if playbackRate != target { playbackRate = target }
        if onEngine {
            guard !isStarting, engineRate != target else { return }
            engineRate = target
            command { await $0.setRate(target) }
            return
        }
        let r = Float(target)
        if player.defaultRate != r { player.defaultRate = r }
        if player.rate > 0, player.rate != r { player.rate = r }
    }

    /// Now Playing — когда сменился трек, индекс или пауза (и после перемотки: `publishedKey = nil`).
    private func publishNowPlaying() {
        if case .stream(let request)? = currentEntry?.content { fetchArtwork(request.artworkURL) }
        let info = nowPlaying
        let hasItem = info != nil
        hasCurrent.withLock { $0 = hasItem }
        // План 19: «Буферизация…» — скорость 0: экран блокировки не убегает вперёд, позиция та же.
        let key = "\(info?.id ?? "-")|\(currentIndex ?? -1)|\(isPlaying)|\(isBuffering)|\(playbackRate)"
        if key != publishedKey {
            publishedKey = key
            nowPlayingSink(info, elapsedSeconds, isPlaying && !isBuffering ? playbackRate : 0)
        }
    }

    /// Миниатюра потока (прослушки или очереди) для экрана блокировки: один раз на ссылку, без cookie.
    /// Пришла — опубликовать заново. Не скачалась — экран блокировки без картинки, музыка от этого не страдает.
    private func fetchArtwork(_ url: URL?) {
        guard let url, !remoteArtwork.isRequested(url) else { return }
        remoteArtwork.begin(url)
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        let transport = artworkTransport
        Task { [weak self] in
            var data: Data?
            if let (body, response) = try? await transport(request),
               let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status), !body.isEmpty {
                data = body
            }
            guard let self else { return }
            remoteArtwork.finish(url, data: data)
            guard data != nil, nowPlaying?.artwork == .remote(url) else { return }
            publishedKey = nil
            sync()
        }
    }

    /// Для тестов: миниатюра потока уже скачана.
    func hasRemoteArtwork(for url: URL) -> Bool { remoteArtwork.data(for: url) != nil }

    /// Файлы этих обложек переписаны на диске (разовый проход «квадратные обложки»): экран блокировки перечитывает
    /// обложку того, что играет.
    public func coverFilesRewritten(_ sha256s: Set<String>) {
        lockScreenArtwork.invalidate(sha256s: sha256s)
        guard case .library(let sha)? = nowPlaying?.artwork, sha256s.contains(sha) else { return }
        publishedKey = nil
        sync()
    }

    private static func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    // MARK: - Сессия (перезапуск приложения)

    /// Что вышло у `restore`.
    public struct SessionRestore: Equatable, Sendable {
        /// Сколько элементов встало в очередь и сколько выпало (трека нет в библиотеке, поток не добыть).
        public var restored: Int
        public var dropped: Int
        /// Текущий прошлого запуска выпал: стоит следующий уцелевший с нуля (или очередь пуста).
        public var currentDropped: Bool
        /// Плеер уже занят (пользователь успел включить своё) — сессия не тронута.
        public var skipped: Bool

        public init(restored: Int, dropped: Int, currentDropped: Bool, skipped: Bool = false) {
            self.restored = restored
            self.dropped = dropped
            self.currentDropped = currentDropped
            self.skipped = skipped
        }
    }

    /// Снимок для файла сессии: очередь (не больше `PlayerSession.entryLimit` вокруг текущего), текущий, исходный
    /// порядок перемешанного, режимы, позиция. Поток прослушки — очередью из одного потока. Играть нечего — nil.
    public func sessionSnapshot(at date: Date = Date()) -> PlayerSession? {
        let entries: [QueueEntry]
        let index: Int
        if let stream {
            entries = [QueueEntry(.stream(StreamRequest(stream)))]
            index = 0
        } else {
            guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
            let window = PlayerSession.window(count: queue.count, around: currentIndex)
            entries = Array(queue[window])
            index = currentIndex - window.lowerBound
        }
        var original: [UUID]?
        if isShuffled, stream == nil {
            let kept = Set(entries.map(\.slot))
            original = originalOrder.map(\.slot).filter { kept.contains($0) }
        }
        let elapsed = restoredPosition ?? elapsedSeconds
        return PlayerSession(entries: entries.map(PlayerSession.Entry.init), currentIndex: index,
                             originalOrder: original, isShuffled: isShuffled, repeatMode: repeatMode,
                             position: elapsed.isFinite ? max(0, elapsed) : 0, savedAt: date)
    }

    /// Что меняет снимок сессии сразу (`PlayerSessionSchedule`): текущее место, очередь, игра/пауза, режимы, перемотка.
    /// Позиция сюда не входит — её пишет раз в несколько секунд расписание.
    public var sessionMark: PlayerSessionSchedule.Mark {
        PlayerSessionSchedule.Mark(current: currentEntry?.slot, count: queue.count, last: queue.last?.slot,
                                   stream: stream?.id, isPlaying: isPlaying, isShuffled: isShuffled,
                                   repeatMode: repeatMode, seeks: seekCount, swaps: audioSwapCount)
    }

    /// Сессия прошлого запуска: очередь, текущий, режимы и позиция — на ПАУЗЕ. Ничего не собирается и не звучит:
    /// ни файла, ни ссылки, ни аудиосессии (чужой звук не глохнет); экран и экран блокировки показывают текущий,
    /// «Играть» (здесь или на экране блокировки) собирает его с сохранённой секунды (`restoredPosition`).
    /// - tracks: треки библиотеки по id — трека нет (удалили) — он выпадает;
    /// - stream: поток → что ставить (поток, если его ссылку можно добыть при игре; трек, если он теперь в библиотеке);
    ///   nil — выпадает честно, без подставного элемента.
    /// Текущий выпал — следующий уцелевший (при повторе всего — и с начала) с нуля; некого — плеер пуст. Позиция за
    /// концом трека — 0; у подкаста — его собственное продолжение (`resumeOffset`), а не снимка. Плеер уже что-то
    /// играет или стоит — ничего (`skipped`).
    @discardableResult
    public func restore(_ session: PlayerSession, tracks: [String: LibraryTrack],
                        stream resolveStream: (StreamRequest) -> QueueEntry.Content?) -> SessionRestore {
        guard queue.isEmpty, stream == nil, currentIndex == nil, !isStarting, session.isValid else {
            return SessionRestore(restored: 0, dropped: 0, currentDropped: false, skipped: true)
        }
        var entries: [QueueEntry] = []
        var placed: [Int: Int] = [:]                 // индекс в снимке → индекс в очереди
        var slots = Set<UUID>()
        for (i, saved) in session.entries.enumerated() {
            let content: QueueEntry.Content?
            switch saved.item {
            case .track(let id): content = tracks[id].map { .track($0) }
            case .stream(let request): content = resolveStream(request)
            }
            guard let content else { continue }
            // Место повторилось (файл правили руками) — новое: очередь различает элементы по месту.
            let slot = slots.insert(saved.slot).inserted ? saved.slot : UUID()
            placed[i] = entries.count
            entries.append(QueueEntry(content, slot: slot))
        }
        let dropped = session.entries.count - entries.count
        var index = placed[session.currentIndex]
        let currentDropped = index == nil
        if index == nil {
            index = (session.currentIndex + 1 ..< session.entries.count).lazy.compactMap { placed[$0] }.first
            if index == nil, session.repeatMode == .all, !entries.isEmpty { index = 0 }
        }
        guard let index else {
            return SessionRestore(restored: 0, dropped: session.entries.count, currentDropped: true)
        }
        // Перемешано: исходный порядок — по местам уцелевших; чего в нём нет — в конец.
        var original = entries
        if session.isShuffled, let order = session.originalOrder {
            let bySlot = Dictionary(entries.map { ($0.slot, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<UUID>()
            original = order.compactMap { seen.insert($0).inserted ? bySlot[$0] : nil }
            original += entries.filter { !seen.contains($0.slot) }
        }
        let current = entries[index]
        var position = currentDropped || !session.position.isFinite ? 0 : max(0, session.position)
        if let duration = Self.listedDuration(of: current), position >= duration { position = 0 }
        if case .track(let track) = current.content, track.isPodcast, let resumeOffset {
            position = resumeOffset(track) ?? 0      // план 26: продолжение подкаста — его собственное
        }
        nextGeneration()
        queue = entries
        originalOrder = original
        isShuffled = session.isShuffled
        repeatMode = session.repeatMode
        NowPlaying.reflect(shuffle: isShuffled)
        NowPlaying.reflect(repeat: repeatMode)
        exactDurations = [:]
        mixedStreamSlots = []
        failure = nil
        currentIndex = index
        elapsedSeconds = position
        startPosition = position
        restoredPosition = position
        wantsPlaying = false
        isPlaying = false
        applyEndAction()
        publishedKey = nil
        sync()                                       // экран блокировки: текущий на паузе с этой секунды
        return SessionRestore(restored: entries.count, dropped: dropped, currentDropped: currentDropped)
    }

    /// Длительность элемента по библиотеке или поиску (файл ещё не открыт); неизвестна — nil.
    private static func listedDuration(of entry: QueueEntry) -> Double? {
        switch entry.content {
        case .track(let track): track.durationMs > 0 ? Double(track.durationMs) / 1_000 : nil
        case .stream(let request): request.durationSeconds.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    // MARK: - Свой движок (план 10b)

    /// Команда движку после всех прежних. Результат можно дождаться (`.value`), можно нет.
    @discardableResult
    private func command<T: Sendable>(_ body: @escaping @Sendable (LocalEngine) async -> T) -> Task<T, Never> {
        let previous = commandTail
        let local = local!
        let task = Task { () -> T in
            await previous?.value
            return await body(local)
        }
        commandTail = Task { _ = await task.value }
        return task
    }

    /// Элемент движка для трека очереди index (новый токен, если не дан).
    private func engineItem(_ index: Int, token: UInt64? = nil) -> LocalEngine.Item {
        let t: UInt64
        if let token {
            t = token
        } else {
            lastToken += 1
            t = lastToken
        }
        tokenIndex[t] = index
        switch queue[index].content {
        case .track(let track):
            return LocalEngine.Item(token: t, trackID: track.id, url: paths.url(forRelativePath: track.fileRelativePath),
                                    gainDB: loudnessNormalization.gainDB(for: track.gainDB), peakDB: track.peakDB)
        case .stream(let request):
            // Сюда попадает только готовый поток (план 19): upcomingIndices и startOnEngine обходят неготовые.
            return LocalEngine.Item(token: t, trackID: request.id, stream: prepared[queue[index].slot]!)
        }
    }

    /// Что играет за index без паузы: следующий по порядку, при повторе всего — с начала после последнего,
    /// при повторе одного — он же. Не больше `upcomingCount`.
    func upcomingIndices(after index: Int) -> [Int] {
        guard !queue.isEmpty else { return [] }
        var result: [Int] = []
        var i = index
        while result.count < Self.upcomingCount {
            switch repeatMode {
            case .one: break
            case .all: i = (i + 1) % queue.count
            case .off:
                i += 1
                guard i < queue.count else { return result }
            }
            // Поток очереди: готовый (план 19) — в движок за текущим без паузы; неготовый — движок на нём стоп,
            // а `prefetchFollowingStream` его готовит (не успел — `start(at:)` на стыке).
            if queue[i].isStream, prepared[queue[i].slot] == nil { return result }
            result.append(i)
        }
        return result
    }

    /// Старт с трека index: он и следующие — в движок. Битый (нет файла, не открылся) пропускается с `failure`.
    private func startOnEngine(at index: Int, autoplay: Bool, from position: Double) async {
        let generation = nextGeneration()
        // Поток или прежняя очередь AVQueuePlayer — снять.
        releaser.retire(player.items())
        player.pause()
        player.removeAllItems()
        itemIndex = [:]
        currentIndex = index
        elapsedSeconds = position
        startPosition = position
        wantsPlaying = autoplay
        isStarting = true
        isPlaying = autoplay
        tokenIndex = [:]
        currentToken = nil
        upcomingTokens = []
        fileDuration = nil
        handoffs = [:]                           // план 12: обрезки прежнего старта уже не наши
        transitionsStale = false                 // план 12: старт и так считает переходы заново
        isBuffering = false                      // «Буферизация» прежнего старта: его токены уже не наши
        var next = index
        var from = position
        while next < queue.count {
            if queue[next].isStream {
                guard byteStore != nil else {
                    // Без хранилища поток очереди играет путём AVQueuePlayer (план 16).
                    await start(at: next, autoplay: autoplay)
                    return
                }
                if prepared[queue[next].slot] == nil {
                    // Пока добывается голова потока, прежний звук не играет дальше (как у AVQueuePlayer).
                    command { await $0.stop() }
                }
                // План 19: ссылка → запись → голова; не Opus — AVQueuePlayer; сбой — следующий, как у битого файла.
                let outcome = await prepareStream(queue[next])
                guard generation == self.generation else { return }
                switch outcome {
                case .ready:
                    break
                case .fallback:
                    stopEngine()
                    await startOnQueuePlayer(at: next, autoplay: autoplay, from: from)
                    return
                case .resolved(let item):
                    stopEngine()
                    await startOnQueuePlayer(at: next, autoplay: autoplay, from: from, firstStreamItem: item)
                    return
                case .failed(let error):
                    failure = error
                    next += 1
                    from = 0
                    continue
                }
            }
            let head = engineItem(next)
            let upcoming = withCrossfades(upcomingIndices(after: next).map { engineItem($0) }, after: next)
            let start = from
            let speed = rate(of: queue[next])                 // план 26: скорость — сразу со стартом, без перезапуска
            engineRate = speed
            let task = command { local -> Result<Double, PlayerError> in
                do throws(PlayerError) {
                    return .success(try await local.play([head] + upcoming, from: start, autoplay: autoplay,
                                                         rate: speed))
                } catch {
                    return .failure(error)
                }
            }
            let result = await task.value
            guard generation == self.generation else { return }
            switch result {
            case .success(let duration):
                currentIndex = next
                currentToken = head.token
                upcomingTokens = upcoming.map(\.token).filter { tokenIndex[$0] != nil }
                fileDuration = duration
                if next != index { elapsedSeconds = 0 }
                isStarting = false
                applyPendingStreamRoutingChange()
                if transitionsStale {
                    // План 12: анализ или настройки поменялись, пока собирался старт.
                    transitionsStale = false
                    refillUpcoming()
                }
                if wantsPlaying, !autoplay {
                    // Пока собиралось на паузе, нажали «играть» (`resume` при isStarting только запоминает намерение).
                    command { await $0.resume() }
                }
                publishedKey = nil
                sync()
                prefetchFollowingStream()
                releaseUnneeded()
                return
            case .failure(let error):
                failure = error
                tokenIndex = [:]
                next += 1
                from = 0
            }
        }
        // Играть нечего: остаёмся на последнем проваленном треке, чтобы UI показал, какой именно.
        isStarting = false
        currentIndex = queue.count - 1
        wantsPlaying = false
        applyPendingStreamRoutingChange()
        sync()
    }

    /// Текущий сменился (стык) или очередь переставлена: за текущим в движке — то, что сейчас должно идти следом.
    /// Уже стоящие с тем же индексом сохраняют токены (их файлы движок не трогает).
    @discardableResult
    private func refillUpcoming() -> Task<Void, Never>? {
        guard onEngine, let currentToken, let index = tokenIndex[currentToken] else { return nil }
        var items: [LocalEngine.Item] = []
        var reuse = true
        for (k, i) in upcomingIndices(after: index).enumerated() {
            if reuse, k < upcomingTokens.count, tokenIndex[upcomingTokens[k]] == i {
                items.append(engineItem(i, token: upcomingTokens[k]))
            } else {
                reuse = false
                items.append(engineItem(i))
            }
        }
        for t in upcomingTokens where !items.contains(where: { $0.token == t }) { tokenIndex[t] = nil }
        upcomingTokens = items.map(\.token)
        let planned = withCrossfades(items, after: index)      // план 12
        prefetchFollowingStream()
        return command { await $0.setUpcoming(after: currentToken, planned) }
    }

    /// За текущим треком движка — поток очереди: его ссылка добывается сейчас, пока трек играет (`StreamLinks.prefetch`:
    /// пре-резолв прослушки в кэш ссылок), — на стыке `resolve` берёт её из кэша и не ждёт сети. Путь AVQueuePlayer
    /// и так собирает поток, когда тот стал следующим (`appendUpcoming`). Один раз на место в очереди.
    private func prefetchFollowingStream() {
        guard onEngine, let links = streamLinks, let index = currentIndex else { return }
        if byteStore != nil {
            prepareFollowingStream(after: index)
            return
        }
        guard let following = streamAfter(index),
              case .stream(let request) = queue[following].content, prefetchedSlot != queue[following].slot else { return }
        prefetchedSlot = queue[following].slot
        Task { await links.prefetch(request) }
    }

    /// Движок — стоп (поток, стоп очереди, переключение на AVQueuePlayer). Не играл — ничего.
    private func stopEngine() {
        guard local != nil, engineActive else { return }
        engineActive = false
        tickTask?.cancel()
        tickTask = nil
        tickInterval = nil
        command { await $0.stop() }
        tokenIndex = [:]
        currentToken = nil
        upcomingTokens = []
        fileDuration = nil
        handoffs = [:]
        isBuffering = false
        for track in prepared.values { track.close() }
        prepared = [:]
        preparedFromYouTubeCache = []
    }

    /// Стал звучать token: он текущий, за ним — следующие.
    private func adopt(_ token: UInt64) {
        guard let index = tokenIndex[token] else { return }
        if let old = currentToken, old != token { tokenIndex[old] = nil }
        if let k = upcomingTokens.firstIndex(of: token) { upcomingTokens.removeFirst(k + 1) }
        currentToken = token
        currentIndex = index
        let entry = queue[index]
        if preparedFromYouTubeCache.contains(entry.slot), case .stream(let request) = entry.content {
            streamLinks?.didUseYouTubeCache(request)
        }
        elapsedSeconds = 0
        fileDuration = nil
        publishedKey = nil
        refillUpcoming()
        releaseUnneeded()
    }

    func handle(_ event: LocalEngine.Event) {
        guard onEngine else { return }
        switch event {
        case .finished(let token, let next):
            guard tokenIndex[token] != nil else { return }       // прежний старт: уже не наш
            if let next, tokenIndex[next] != nil {
                adopt(next)
                tokenIndex[token] = nil
                handoffs[token] = nil
            } else if token == currentToken {
                let index = tokenIndex[token]
                // Очередь доиграла: пауза на последнем треке; `resume` начнёт его заново.
                tokenIndex = [:]
                currentToken = nil
                upcomingTokens = []
                if let index, let following = streamAfter(index) {
                    // За треком — поток очереди (план 16): движок на нём остановился, дальше играет AVQueuePlayer.
                    // Экран сразу показывает поток; пока он собирается, очередь не «пуста» (`isIdle`).
                    // Ссылка уже в кэше (`prefetchFollowingStream`); повтор всего вернётся к месту — добыть снова.
                    prefetchedSlot = nil
                    currentIndex = following
                    elapsedSeconds = 0
                    startPosition = 0
                    isStarting = true
                    Task { await start(at: following) }
                } else {
                    wantsPlaying = false
                }
            }
        case .failed(let token, let error):
            guard tokenIndex[token] != nil else { return }
            failure = error
            upcomingTokens.removeAll { $0 == token }
            if token != currentToken { tokenIndex[token] = nil }
        case .buffering(let token, let on):
            guard tokenIndex[token] != nil else { return }
            isBuffering = on
        case .handoff(let token, let exit, let length):
            guard tokenIndex[token] != nil else { return }
            handoffs[token] = exit.map { Handoff(exit: $0, length: length) }
        case .playback(let playing):
            guard !isStarting else { return }
            wantsPlaying = playing
        }
        sync()
    }

    /// Индекс потока очереди, который идёт сразу за index (при повторе всего — и с начала после последнего); nil — нет.
    private func streamAfter(_ index: Int) -> Int? {
        guard repeatMode != .one, !queue.isEmpty else { return nil }
        let following = repeatMode == .all ? (index + 1) % queue.count : index + 1
        guard queue.indices.contains(following), queue[following].isStream else { return nil }
        return following
    }

    /// Позиция и текущий — из последнего отрисованного буфера движка. На паузе — то, что записано при паузе
    /// или перемотке (позиция узла там старая).
    private func syncEngine() {
        if wantsPlaying, !isStarting, let local, let p = local.position(), tokenIndex[p.token] != nil {
            if p.token != currentToken { adopt(p.token) }
            elapsedSeconds = p.seconds
            fileDuration = handoffs[p.token]?.length ?? p.duration   // план 12: обрезанный под переход — длина файла
        }
        isPlaying = isStarting ? wantsPlaying : (wantsPlaying && currentToken != nil)
        updateEngineTick()
    }

    /// Тик позиции движка: 0,5 с на экране, 5 с в фоне (журнал, сессия, подкасты), остановлен на паузе.
    private func updateEngineTick() {
        let active = onEngine && (isPlaying || isStarting)
        guard active else {
            tickTask?.cancel()
            tickTask = nil
            tickInterval = nil
            return
        }
        let interval: Duration = isInBackground ? .seconds(5) : .milliseconds(500)
        if tickTask != nil, tickInterval == interval { return }
        tickTask?.cancel()
        tickInterval = interval
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if self.onEngine, self.isPlaying || self.isStarting {
                    self.sync()
                } else {
                    self.tickTask = nil
                    self.tickInterval = nil
                    return
                }
            }
        }
    }

    // MARK: - Потоки на своём движке (план 19)

    enum PreparedStream {
        case ready(StreamTrack)
        /// Не Opus, не YouTube или нет хранилища: этот поток играет AVQueuePlayer (план 16).
        case fallback
        case resolved(AVPlayerItem)
        case failed(PlayerError)
    }

    /// Поток места entry — к движку: запись целиком (офлайн) или ссылка (известная прослушке, иначе `StreamLinks`) →
    /// клиент воспроизведения записи → голова WebM. Готовый — в `prepared`; точная длительность — из Info.
    func prepareStream(_ entry: QueueEntry, ahead: Bool = false) async -> PreparedStream {
        guard case .stream(let request) = entry.content else { return .fallback }
        if let ready = prepared[entry.slot] {
            if !ahead, preparedFromYouTubeCache.contains(entry.slot) { streamLinks?.didUseYouTubeCache(request) }
            return .ready(ready)
        }
        // Ссылка прослушки — одноразовая: берётся сейчас, даже если запись уже целиком (не залёживается до другого раза).
        guard let store = byteStore, let links = streamLinks, let videoID = request.youtubeVideoID else { return .fallback }
        let policy = links.youtubeCache(request)
        guard !ahead || (policy == .first && !links.deferUntilStart(request)) else { return .fallback }
        let revision = streamPreparationRevision
        let known = knownLinks.removeValue(forKey: request.id)
        let complete = policy == .disabled ? nil : store.complete(videoID: videoID)
        do {
            let link: StreamLink?
            if complete != nil, policy == .first {
                link = nil
            } else if let known {
                link = known
            } else {
                do {
                    if ahead, let resolveAhead = links.resolveAhead {
                        link = try await resolveAhead(request)
                    } else {
                        link = try await links.resolve(request)
                    }
                } catch {
                    try Task.checkCancellation()
                    guard complete != nil, !(error is CancellationError), (error as? URLError)?.code != .cancelled else {
                        throw error
                    }
                    link = nil
                }
            }
            var useCache = link == nil || link?.provider == .youtube || link?.bytes?.key.videoID == videoID
            if !useCache || complete == nil, let link, link.bytes == nil {
                guard !ahead else { return .fallback }
                do {
                    return .resolved(try await makeStreamItem(request, slot: entry.slot, resolved: link))
                } catch {
                    try Task.checkCancellation()
                    guard complete != nil, !(error is CancellationError) else { throw error }
                    useCache = true
                }
            }
            let track: StreamTrack
            let cached = useCache && complete != nil
            if useCache, let complete {
                track = try await StreamTrack.open(entry: complete, source: nil, refresh: nil)
            } else {
                guard let source = link?.bytes else { return .fallback }
                track = try await StreamTrack.open(entry: store.entry(source.key), source: source, refresh: {
                    [weak self] in
                    guard let self else { throw ByteFetchError.noLink }
                    return try await self.refreshLink(request, videoID: source.key.videoID)
                })
            }
            guard !ahead || revision == streamPreparationRevision else {
                track.close()
                return .fallback
            }
            if let existing = prepared[entry.slot] {
                track.close()                         // подготовили дважды (стык и заранее): оставить первый
                return .ready(existing)
            }
            guard queue.contains(where: { $0.slot == entry.slot }) else {
                // Пока готовили, очередь сменилась: место ушло — клиента записи не держать (скачанное остаётся).
                track.close()
                return .fallback
            }
            prepared[entry.slot] = track
            if cached {
                preparedFromYouTubeCache.insert(entry.slot)
                if !ahead { links.didUseYouTubeCache(request) }
            }
            exactDurations[entry.slot] = track.durationSeconds
            return .ready(track)
        } catch {
            return .failed(Self.streamError(id: request.id, error))
        }
    }

    /// План движка обрывается на неготовом потоке — подготовить его, пока играет то, что перед ним; готов — встаёт
    /// за текущим (`refillUpcoming`): стык без паузы. Один раз на место (`prefetchedSlot`).
    private func prepareFollowingStream(after index: Int) {
        let ahead = upcomingIndices(after: index)
        guard ahead.count < Self.upcomingCount, let following = streamAfter(ahead.last ?? index),
              prepared[queue[following].slot] == nil, prefetchedSlot != queue[following].slot else { return }
        let entry = queue[following]
        prefetchedSlot = entry.slot
        Task {
            guard case .ready = await prepareStream(entry, ahead: true) else { return }
            refillUpcoming()
        }
    }

    /// Ссылка потока протухла (403, expire): забыть кэш и добыть заново тем же путём, что у очереди.
    private func refreshLink(_ request: StreamRequest, videoID: String) async throws -> ByteLink {
        guard let links = streamLinks else { throw ByteFetchError.noLink }
        if let refresh = links.refreshYouTube { return try await refresh(videoID) }
        links.forget(request)
        guard let link = try await links.resolve(request).bytes?.link else { throw ByteFetchError.noLink }
        return link
    }

    /// Ошибка подготовки потока → по-русски: хранилище и таймаут — сеть; голова не WebM — сам поток.
    static func streamError(id: String, _ error: Error) -> PlayerError {
        if let e = error as? PlayerError { return e }
        if let e = error as? ByteFetchError { return .streamFailed(id: id, network: e != .badRange && e != .disk) }
        if error is URLError { return .streamFailed(id: id, network: true) }
        return .streamFailed(id: id, network: false)
    }

    /// Готовые потоки, которых больше нет в движке (доиграли, убраны, очередь сменилась), — отпустить: докачивать их
    /// незачем, скачанное остаётся в хранилище.
    private func releaseUnneeded() {
        let live = Set(tokenIndex.values.compactMap { queue.indices.contains($0) ? queue[$0].slot : nil })
        for (slot, track) in prepared where !live.contains(slot) {
            track.close()
            prepared[slot] = nil
            preparedFromYouTubeCache.remove(slot)
        }
    }

    // MARK: - Переходы по битам (план 12)

    /// Анализ или настройки переходов поменялись: переходы следующих в движке — заново (движок перекладывает только
    /// ещё не прочитанное в плеер). Пока собирается старт — сразу после него.
    public func refreshTransitions() {
        guard onEngine else { return }
        if isStarting {
            transitionsStale = true
            return
        }
        refillUpcoming()
    }

    /// Переходы в items (следующие за index в движке): в каждый — из предыдущего по очереди. Повтор одного (тот же
    /// индекс) — без перехода.
    private func withCrossfades(_ items: [LocalEngine.Item], after index: Int) -> [LocalEngine.Item] {
        guard let planner = transitionPlanner else { return items }
        var previous = index
        return items.map { item in
            guard let i = tokenIndex[item.token] else { return item }
            defer { previous = i }
            guard i != previous else { return item }
            var item = item
            item.crossfade = planner(queue[previous], queue[i])
            return item
        }
    }

    /// Перемешанный хвост — в порядок приложения (`arrangeShuffled`), если это те же места.
    private func arranged(_ rest: [QueueEntry], after previous: QueueEntry?) -> [QueueEntry] {
        guard let arrange = arrangeShuffled else { return rest }
        let result = arrange(rest, previous)
        guard result.count == rest.count, Set(result.map(\.slot)) == Set(rest.map(\.slot)) else { return rest }
        return result
    }

    /// Дождаться всех отданных движку команд: тесты; «Распознать» — пауза дошла до движка, прежде чем аудиосессия
    /// переключится на запись.
    public func settleEngine() async {
        await commandTail?.value
    }
}
