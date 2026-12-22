import Analysis
import AnalysisStore
import Foundation
import os
import Core
import Library
import Packer
import Recognizer
import Sourcing

public enum DownloadState: Equatable, Sendable {
    case queued
    case resolving
    case downloading(received: Int64, total: Int64?)
    case packing
    case done(trackID: String)
    case failed(DownloadFailure)
    /// Остановлено пользователем («Остановлено»): не ошибка, в библиотеке ничего не появилось.
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .resolving, .downloading, .packing: true
        case .done, .failed, .cancelled: false
        }
    }
}

/// Причина отказа. rawValue — значение download_job.fail_reason (план 05).
public enum DownloadFailure: String, Error, Equatable, Sendable {
    case youtubeExtraction = "youtube_extraction"
    /// YouTube не пускает эту сеть (проверка «не робот», 429): не сбой извлечения, повтор — не раньше чем через 30 мин.
    case youtubeBlocked = "youtube_blocked"
    case youtubeNoAudioStream = "youtube_no_audio_stream"
    case network
    case noSpace = "no_space"
    case unsupportedCodec = "unsupported_codec"
    case corruptSource = "corrupt_source"
    case packFailed = "pack_failed"
    case commitFailed = "commit_failed"
    /// План 06: источник (не YouTube) не отдал файл — 401/403/404/410, отказ, защита, непонятный ответ.
    case sourceUnavailable = "source_unavailable"
    /// Jamendo: автор запретил скачивание.
    case downloadNotAllowed = "download_not_allowed"
    /// Источник строки выключен в Настройках (или без ключа), а другого нет.
    case sourcesDisabled = "sources_disabled"
    /// План 29: источнику нужен вход (Яндекс без токена или с отозванным), а другого нет.
    case signInRequired = "sign_in_required"
    /// План 29: без подписки источник отдаёт только отрывок (Яндекс без Плюса) — отрывок не сохраняем.
    case subscriptionRequired = "subscription_required"
    /// План 30: источник закрыл трек для страны (SoundCloud `policy: BLOCK`) — повтор не поможет.
    case regionBlocked = "region_blocked"
    /// «Скачать из другого источника…»: эта версия уже лежит в библиотеке отдельным треком — звук не меняем.
    case alreadyInLibrary = "already_in_library"
    /// «Скачать из другого источника…»: трек, которому меняли звук, удалили, пока качалось.
    case trackGone = "track_gone"

    /// Честная причина стены сети: советы — другая сеть или подождать (обновлять YouTubeKit незачем).
    public static let blockedMessageRU =
        "YouTube временно не пускает эту сеть (проверка «не робот»). Попробуйте через сотовую сеть или VPN, либо позже"

    public var messageRU: String {
        switch self {
        case .youtubeExtraction: "YouTube изменил защиту — нужно обновить YouTubeKit"
        case .youtubeBlocked: Self.blockedMessageRU
        case .youtubeNoAudioStream: "У этой песни нет подходящей звуковой дорожки"
        case .network: "YouTube не отвечает — проверь сеть или VPN"
        case .noSpace: "Не хватает места на iPhone"
        case .unsupportedCodec: "Этот формат не поддерживается"
        case .corruptSource: "Файл скачался битым — попробуй ещё раз"
        case .packFailed: "Не удалось упаковать трек"
        case .commitFailed: "Не удалось записать трек в библиотеку"
        case .sourceUnavailable: "Источник не отдал файл — попробуй позже"
        case .downloadNotAllowed: "Автор запретил скачивание — можно только слушать"
        case .sourcesDisabled: "Источник выключен — включи его в Настройках"
        case .signInRequired: "Войди в Яндекс в Настройках"
        case .subscriptionRequired: "Нужна подписка Плюс — без неё Яндекс отдаёт только 30-секундный отрывок"
        case .regionBlocked: "Трек закрыт для этой страны"
        case .alreadyInLibrary: "Эта версия уже есть в библиотеке отдельным треком"
        case .trackGone: "Этого трека уже нет в библиотеке"
        }
    }

    /// Ошибки resolve и загрузки.
    public init(_ error: Error) {
        switch error {
        case let e as SourceError:
            switch e {
            case .youtubeExtraction: self = .youtubeExtraction
            case .youtubeBlocked: self = .youtubeBlocked
            case .youtubeNoAudioStream: self = .youtubeNoAudioStream
            case .searchFailed: self = .network
            }
        case let e as FetchError:
            switch e {
            case .http(let status): self = status == 403 ? .youtubeExtraction : .network
            case .lengthMismatch: self = .corruptSource
            }
        case let e as ByteFetchError:
            switch e {
            case .http(let status): self = status == 403 ? .youtubeExtraction : .network
            case .badRange: self = .corruptSource
            case .network, .noLink: self = .network
            case .disk: self = .noSpace
            }
        case let e as PackError:
            self = DownloadFailure(pack: e)
        case let e as SourceAccessError:
            self = DownloadFailure(access: e)
        case is URLError:
            // timedOut, networkConnectionLost, cannotFindHost, cannotConnectToHost, notConnectedToInternet,
            // dnsLookupFailed и прочее транспортное: у пользователя одна причина и один совет.
            self = .network
        default:
            let ns = error as NSError
            let outOfSpace = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError)
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC))
            self = outOfSpace ? .noSpace : .network
        }
    }

    /// Контракт PackError → fail_reason из дорожной карты.
    public init(pack error: PackError) {
        switch error {
        case .unsupportedCodec, .unsupportedChannels, .noOpusTrack, .unsupportedLacing:
            self = .unsupportedCodec
        case .outOfSpace:
            self = .noSpace
        case .badOpusHead, .emptyPacket, .malformedContainer, .sourceUnreadable, .verificationFailed:
            self = .corruptSource
        case .coreAudio, .cancelled:
            self = .packFailed
        }
    }
}

/// Сохранение найденного трека (intent save): resolve → загрузка в Staging → pack → обложка → commitVersion.
/// Одновременно идут не больше `maxConcurrent` сохранений, остальные ждут в очереди («в очереди»). Одиночный ⤓
/// встаёт перед треками групп (альбом, «Скачать всё»), но в тот же потолок. Любое сохранение можно остановить:
/// по треку, по группе или все сразу.
public actor DownloadQueue {
    /// Допуск сверки длительности упакованного файла с параметром dur источника.
    public static let durationToleranceSeconds = 1.0
    static let log = Logger(subsystem: "plastinka", category: "download")

    /// Потолок на resolve: YouTubeKit на устройстве бывал молча зависшим.
    public static let resolveTimeoutSeconds: Double = 30
    /// Сколько сохранений идёт одновременно (resolve + загрузка + упаковка).
    public static let defaultMaxConcurrent = 2

    let source: any MusicSource
    let store: LibraryStore
    let covers: CoverStore
    let fetcher: StreamFetcher
    let imageTransport: StreamFetcher.Transport
    /// Ступень качества (план 07): читается при каждой упаковке — выбор в «Настройках» действует на следующую загрузку.
    let stepSource: @Sendable () -> QualityStep
    var step: QualityStep { stepSource() }
    /// План 26: правило подкастов (авто, порог, «Качество подкастов») — читается на каждое сохранение.
    let podcastPolicy: @Sendable () -> PodcastPolicy
    let resolveTimeout: Double
    let maxConcurrent: Int
    let thermalState: @Sendable () -> ProcessInfo.ThermalState
    /// Только для тестов: между упаковкой и проверкой отмены (отмена посреди pack).
    let afterPack: @Sendable () async -> Void
    /// План 19: общее хранилище байтов потоков (YouTube). nil — прежний `StreamFetcher`.
    let bytes: ByteStore?

    /// Сохранение одного трека. Повторный save того же трека, пока он идёт, присоединяется к нему (joiners)
    /// и не создаёт дубль (passport_source не уникален, защита только здесь).
    struct Job {
        let token = UUID()
        let candidate: Candidate
        /// «Скачать из другого источника…»: трек, чей звук заменяет этот файл; nil — обычное сохранение (новый трек).
        var replacing: String? = nil
        /// «Скачать из другого источника…» у ожидающего: его прежний ключ («yandex:123»). Его собственная загрузка
        /// успела записаться до «стопа» — этот файл заменяет звук того трека, второго трека не будет.
        var supersedes: String? = nil
        /// Группы, в которые трек поставлен («Скачать альбом», «Скачать всё»): по ним его останавливают.
        var groups: Set<String>
        /// Одиночный ⤓: в очереди встаёт перед треками групп.
        let urgent: Bool
        let continuation: AsyncStream<DownloadState>.Continuation
        var joiners: [AsyncStream<DownloadState>.Continuation] = []
        var task: Task<Void, Never>?
    }

    /// Задачи по ключу provider:providerID — ждущие и идущие.
    var jobs: [String: Job] = [:]
    /// Ждут слота, по порядку.
    var waiting: [String] = []
    /// Остановленные, но ещё идущие (упаковка доводится): итог уйдёт им, когда задача закончится.
    var stopping: [UUID: Job] = [:]
    /// Занятые слоты: задача держит слот до своего конца, даже остановленная.
    var running = 0

    public init(source: any MusicSource, store: LibraryStore, covers: CoverStore,
                fetcher: StreamFetcher = StreamFetcher(),
                imageTransport: @escaping StreamFetcher.Transport = { try await URLSession.shared.data(for: $0) },
                step: QualityStep? = nil,
                stepSource: @escaping @Sendable () -> QualityStep = { QualityStep.stored() },
                resolveTimeout: Double = DownloadQueue.resolveTimeoutSeconds,
                maxConcurrent: Int = DownloadQueue.defaultMaxConcurrent, bytes: ByteStore? = nil,
                podcastPolicy: @escaping @Sendable () -> PodcastPolicy = { PodcastPolicy.stored() }) {
        // `step` задан — ступень постоянная; иначе — `stepSource` (по умолчанию выбранная в «Настройках»).
        let chosen: @Sendable () -> QualityStep
        if let step { chosen = { step } } else { chosen = stepSource }
        self.init(source: source, store: store, covers: covers, fetcher: fetcher, imageTransport: imageTransport,
                  stepSource: chosen, resolveTimeout: resolveTimeout, maxConcurrent: maxConcurrent, afterPack: {},
                  bytes: bytes, podcastPolicy: podcastPolicy)
    }

    /// Тесты: постоянная ступень.
    init(source: any MusicSource, store: LibraryStore, covers: CoverStore, fetcher: StreamFetcher,
         imageTransport: @escaping StreamFetcher.Transport, step: QualityStep, resolveTimeout: Double,
         maxConcurrent: Int, afterPack: @escaping @Sendable () async -> Void, bytes: ByteStore? = nil,
         podcastPolicy: @escaping @Sendable () -> PodcastPolicy = { PodcastPolicy.stored() },
         thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        self.init(source: source, store: store, covers: covers, fetcher: fetcher, imageTransport: imageTransport,
                  stepSource: { step }, resolveTimeout: resolveTimeout, maxConcurrent: maxConcurrent,
                  afterPack: afterPack, bytes: bytes, podcastPolicy: podcastPolicy, thermalState: thermalState)
    }

    init(source: any MusicSource, store: LibraryStore, covers: CoverStore, fetcher: StreamFetcher,
         imageTransport: @escaping StreamFetcher.Transport, stepSource: @escaping @Sendable () -> QualityStep,
         resolveTimeout: Double, maxConcurrent: Int, afterPack: @escaping @Sendable () async -> Void,
         bytes: ByteStore? = nil, podcastPolicy: @escaping @Sendable () -> PodcastPolicy = { PodcastPolicy.stored() },
         thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        self.source = source
        self.store = store
        self.covers = covers
        self.fetcher = fetcher
        self.imageTransport = imageTransport
        self.stepSource = stepSource
        self.resolveTimeout = resolveTimeout
        self.maxConcurrent = max(1, maxConcurrent)
        self.afterPack = afterPack
        self.bytes = bytes
        self.podcastPolicy = podcastPolicy
        self.thermalState = thermalState
    }

    private static func canAnalyzeWhilePacking(_ state: ProcessInfo.ThermalState) -> Bool {
        switch state {
        case .nominal, .fair: true
        case .serious, .critical: false
        @unknown default: false
        }
    }

    /// Состояния одной задачи; поток заканчивается после .done, .failed или .cancelled.
    /// Свободный слот — сразу в работу (.resolving), иначе сначала .queued.
    /// Повторный save того же трека, пока первый идёт, получает .queued и затем итоговое состояние первого;
    /// его группа добавляется к задаче. Уже скачанный трек — сразу .done, без очереди.
    /// supersedes — «Скачать из другого источника…» у ожидающего: его прежний ключ (`Job.supersedes`).
    public func save(_ candidate: Candidate, group: String? = nil, supersedes: String? = nil)
        -> AsyncStream<DownloadState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DownloadState.self)
        let key = candidate.id
        if var job = jobs[key] {
            continuation.yield(.queued)
            job.joiners.append(continuation)
            if let group { job.groups.insert(group) }
            jobs[key] = job
            return stream
        }
        if let existing = try? store.trackID(provider: candidate.provider, providerID: candidate.providerID) {
            continuation.yield(.done(trackID: existing))
            continuation.finish()
            return stream
        }
        var job = Job(candidate: candidate, groups: group.map { [$0] } ?? [], urgent: group == nil,
                      continuation: continuation)
        job.supersedes = supersedes
        jobs[key] = job
        if running < maxConcurrent {
            start(key)
        } else {
            continuation.yield(.queued)
            // Одиночный — за другими одиночными, но перед первым треком группы.
            let index = job.urgent ? (waiting.firstIndex { jobs[$0]?.urgent == false } ?? waiting.endIndex) : waiting.endIndex
            waiting.insert(key, at: index)
        }
        return stream
    }

    /// «Скачать из другого источника…»: тот же путь, что у сохранения (resolve → загрузка → упаковка выбранной
    /// ступенью с проверкой длительности), но файл заменяет звук трека `trackID` (`LibraryStore.replaceAudio`):
    /// id, лайк, плейлисты, журнал, текст, обложка и дата добавления остаются, паспорт — нового источника. Старый
    /// файл удаляется только после записи нового. Отказ на любом шаге — трек как был.
    /// Ключ задачи — `replaceKey` (по нему «Остановить»): с обычным сохранением того же кандидата не склеивается.
    /// Эта версия уже лежит отдельным треком — `.failed(.alreadyInLibrary)`; уже и есть источник трека — сразу .done.
    public func replace(_ candidate: Candidate, trackID: String) -> AsyncStream<DownloadState> {
        let (stream, continuation) = AsyncStream.makeStream(of: DownloadState.self)
        let key = Self.replaceKey(candidateID: candidate.id, trackID: trackID)
        if var job = jobs[key] {
            continuation.yield(.queued)
            job.joiners.append(continuation)
            jobs[key] = job
            return stream
        }
        var job = Job(candidate: candidate, groups: [], urgent: true, continuation: continuation)
        job.replacing = trackID
        jobs[key] = job
        if running < maxConcurrent {
            start(key)
        } else {
            continuation.yield(.queued)
            let index = waiting.firstIndex { jobs[$0]?.urgent == false } ?? waiting.endIndex
            waiting.insert(key, at: index)
        }
        return stream
    }

    /// Ключ задачи замены звука в очереди (для «Остановить»).
    public static func replaceKey(candidateID: String, trackID: String) -> String {
        "replace:\(trackID):\(candidateID)"
    }

    /// Остановить трек: ждущий — сразу «Остановлено»; идущий — запрос гасится, временные файлы удаляются,
    /// в базу ничего не пишется, «Остановлено» приходит, когда задача на самом деле закончилась.
    public func cancel(candidateID: String) {
        stop(candidateID)
    }

    /// Остановить все треки группы (альбом, «Скачать всё»). Уже скачанные треки группы остаются.
    public func cancel(group: String) {
        for (key, job) in jobs where job.groups.contains(group) { stop(key) }
    }

    public func cancelAll() {
        for key in Array(jobs.keys) { stop(key) }
    }

    private func stop(_ key: String) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        if let index = waiting.firstIndex(of: key) {
            waiting.remove(at: index)
            DebugLog.append("save \(key) cancelled stage=queued", paths: store.paths)
            deliver(.cancelled, to: job)
            return
        }
        stopping[job.token] = job
        job.task?.cancel()
    }

    private func start(_ key: String) {
        guard var job = jobs[key] else { return }
        running += 1
        let (candidate, token, continuation, replacing) = (job.candidate, job.token, job.continuation, job.replacing)
        let supersedes = job.supersedes
        job.task = Task {
            let terminal = await self.run(candidate, replacing: replacing, supersedes: supersedes) {
                continuation.yield($0)
            }
            self.ended(key, token: token, terminal: terminal)
        }
        jobs[key] = job
    }

    /// Задача закончилась: слот свободен, итог — её подписчикам (и остановленным тоже: им .cancelled или,
    /// если отмена опоздала к commit, честный .done).
    private func ended(_ key: String, token: UUID, terminal: DownloadState) {
        running -= 1
        if let job = jobs[key], job.token == token {
            jobs[key] = nil
            deliver(terminal, to: job)
        } else if let job = stopping.removeValue(forKey: token) {
            deliver(terminal, to: job)
        }
        while running < maxConcurrent, !waiting.isEmpty {
            start(waiting.removeFirst())
        }
    }

    private func deliver(_ terminal: DownloadState, to job: Job) {
        for continuation in [job.continuation] + job.joiners {
            continuation.yield(terminal)
            continuation.finish()
        }
    }

    /// Промежуточные состояния уходят в emit, итоговое (.done, .failed или .cancelled) возвращается.
    /// Отмена (Task.cancel) проверяется на каждой стадии: resolve и загрузка обрываются сразу, упаковка
    /// обрывается между кусками PCM (план 05), её файл удаляется; commitVersion после отмены
    /// не вызывается. Сырой файл в Staging удаляется всегда (defer).
    /// replacing — «Скачать из другого источника…»: файл заменяет звук этого трека, а не создаёт новый.
    /// supersedes — прежний ключ ожидающего (`Job.supersedes`): проверяется в транзакции записи.
    func run(_ candidate: Candidate, replacing: String? = nil, supersedes: String? = nil,
             emit: @escaping @Sendable (DownloadState) -> Void) async -> DownloadState {
        let paths = store.paths
        let target: AudioReplaceTarget?
        do {
            if let replacing {
                guard let found = try store.audioReplaceTarget(trackID: replacing) else { return .failed(.trackGone) }
                target = found
                DebugLog.append("replace \(found.sourceKey) with=\(candidate.id) track=\(replacing)", paths: paths)
            } else {
                target = nil
            }
            if let existing = try store.trackID(provider: candidate.provider, providerID: candidate.providerID) {
                return Self.alreadySaved(existing, replacing: replacing)
            }
        } catch {
            logFailure(.commit, candidate, error)
            return .failed(.commitFailed)
        }
        if Task.isCancelled { return cancelled(.resolve, candidate) }

        emit(.resolving)
        let stream: ResolvedStream
        let resolveStarted = ContinuousClock.now
        if let bytes, candidate.provider == .youtube, let stored = Self.storedStream(candidate.providerID, bytes: bytes) {
            // План 19: видео уже в хранилище (слушали, радио, поиск) — без resolve; целиком — вообще без сети.
            stream = stored
        } else {
            do {
                // Зависший resolve (YouTubeKit на устройстве) не держит очередь: по сроку — URLError.timedOut.
                // Отмена отвечает сразу, даже если сам resolve её не слышит (Deadline).
                stream = try await Deadline.run(seconds: resolveTimeout) { [source] in
                    try await source.resolve(providerID: candidate.providerID)
                }
            } catch {
                if Task.isCancelled { return cancelled(.resolve, candidate) }
                logFailure(.resolve, candidate, error, extra: "deadline=\(resolveTimeout)s")
                return .failed(DownloadFailure(error, provider: candidate.provider))
            }
        }
        // Другой выпуск той же записи (Яндекс: нет прав на запрошенный) уже в библиотеке — не качаем второй раз.
        if let substitute = stream.substitutedProviderID,
           let existing = try? store.trackID(provider: candidate.provider, providerID: substitute) {
            DebugLog.append("save \(candidate.id) substitute=\(substitute) already saved", paths: paths)
            return Self.alreadySaved(existing, replacing: replacing)
        }
        DebugLog.append(ResolveLog.ok(candidateID: candidate.id, elapsed: .now - resolveStarted,
                                      itag: stream.formatID, via: .save, path: stream.resolvePath,
                                      fallback: stream.fallbackReason), paths: paths)

        let raw = paths.stagingDir.appending(path: "\(UUID().uuidString.lowercased()).\(stream.fileExtension)")
        defer { try? FileManager.default.removeItem(at: raw) }
        do {
            if let bytes, let source = stream.bytes {
                try await fetchThroughStore(source, bytes: bytes, videoID: candidate.providerID, to: raw, emit: emit)
            } else {
                try await fetcher.fetch(stream, to: raw) { received, total in
                    emit(.downloading(received: received, total: total))
                }
            }
        } catch {
            if Task.isCancelled { return cancelled(.fetch, candidate) }
            logFailure(.fetch, candidate, error, host: stream.url.host())
            return .failed(DownloadFailure(error, provider: candidate.provider))
        }
        if Task.isCancelled { return cancelled(.fetch, candidate) }

        emit(.packing)
        let versionID = UUID().uuidString.lowercased()
        let outputBase = paths.musicDir.appending(path: versionID)   // имя файла = id версии
        // План 26: длинное видео YouTube — подкаст: ступень «Качества подкастов» (Эконом), без анализа (переходы,
        // волна и догон его не берут). Длительность до упаковки — из ссылки или строки; вид — по упакованной.
        let policy = podcastPolicy()
        let isVideo = PodcastRule.isYouTubeVideo(provider: candidate.provider, hasAlbum: candidate.album != nil)
        let expected = stream.durationSeconds ?? candidate.durationSeconds.map(Double.init)
        // Замена звука: вид трека не меняется — подкаст пакуется ступенью подкастов, музыка — музыкальной.
        let packsAsPodcast = target.map { $0.kind == .podcast }
            ?? (PodcastRule.autoKind(durationSeconds: expected, isVideo: isVideo, policy: policy) == .podcast)
        let step = packsAsPodcast ? policy.quality.step(music: self.step) : self.step
        let packed: PackedFile
        let analysis: TrackAnalysis?
        do {
            let source = stream.source
            let thermalState = self.thermalState
            // Анализ (темп, доли, тональность) — с того же прохода PCM, что и громкость (спека миксапов §3.3).
            // План 05 (в плане 19): «Остановить» обрывает и упаковку — между кусками PCM, файл удаляется.
            let stop = CancelFlag()
            (packed, analysis) = try await withTaskCancellationHandler {
                try await Offload.run {
                    // При нагреве громкость сохраняется, а анализ для переходов сделает догон.
                    let shouldAnalyze = !packsAsPodcast && Self.canAnalyzeWhilePacking(thermalState())
                    let analyzer = shouldAnalyze ? AudioAnalyzer() : nil
                    let packed = try Packer().pack(raw: raw, source: source, step: step, outputBase: outputBase,
                                                   observer: analyzer, isCancelled: { stop.isSet })
                    return (packed, try? analyzer?.finish())
                }
            } onCancel: {
                stop.set()
            }
        } catch {
            if Task.isCancelled { return cancelled(.pack, candidate) }
            logFailure(.pack, candidate, error)
            return .failed(DownloadFailure(error, provider: candidate.provider))
        }
        await afterPack()
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: packed.url)
            return cancelled(.pack, candidate)
        }
        if let expected = stream.durationSeconds,
           abs(packed.durationSeconds - expected) > Self.durationToleranceSeconds {
            try? FileManager.default.removeItem(at: packed.url)
            DebugLog.append("save \(candidate.id) stage=pack error=duration mismatch expected=\(expected) actual=\(packed.durationSeconds)",
                            paths: paths)
            return .failed(.corruptSource)
        }

        // Замена звука: своя обложка трека остаётся — новую берём, только если её не было.
        let cover = target?.hasCover == true ? nil : await fetchCover(candidate)
        // Последняя проверка: дальше commitVersion синхронный, между ним и этой строкой отмена не вклинится.
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: packed.url)
            return cancelled(.cover, candidate)
        }
        let version = PackedVersion(id: versionID, temporaryURL: packed.url, codec: packed.codec,
                                    kbps: packed.plan.storedKbps(source: stream.source), mode: packed.plan.mode,
                                    step: step, sizeBytes: packed.sizeBytes, loudnessLUFS: packed.loudnessLUFS,
                                    peakDB: packed.peakDBFS, gainDB: packed.gainDB)
        if let replacing {
            let audio = ReplacementAudio(
                version: version,
                passport: Passport(provider: candidate.provider,
                                   providerID: stream.substitutedProviderID ?? candidate.providerID,
                                   source: stream.source, fetchedAt: Date()),
                durationMs: Int((packed.durationSeconds * 1_000).rounded()), cover: cover)
            return await commitReplacement(audio, trackID: replacing, candidate: candidate, analysis: analysis,
                                           packedURL: packed.url)
        }
        let track = NewTrack(title: candidate.title, artistName: candidate.artist, albumTitle: candidate.album,
                             durationMs: Int((packed.durationSeconds * 1_000).rounded()),
                             passport: Passport(provider: candidate.provider, providerID: stream.substitutedProviderID ?? candidate.providerID,
                                                source: stream.source, fetchedAt: Date()),
                             cover: cover, albumBrowseID: candidate.album == nil ? nil : candidate.albumBrowseID,
                             artists: candidate.artists,
                             kind: PodcastRule.autoKind(durationSeconds: packed.durationSeconds, isVideo: isVideo,
                                                        policy: policy))
        do {
            switch try store.commitVersion(version, newTrack: track, unlessSaved: Self.sourceKey(supersedes)) {
            case .saved(let trackID):
                saveAnalysis(analysis, versionID: versionID, trackID: trackID, store: store)
                return .done(trackID: trackID)
            case .alreadySaved(let trackID):
                // Ожидающий успел скачаться сам до «стопа»: выбранный звук заменяет его звук — трек один.
                DebugLog.append("save \(candidate.id) supersedes=\(supersedes ?? "") saved meanwhile as \(trackID) — replace",
                                paths: paths)
                let audio = ReplacementAudio(version: version, passport: track.passport,
                                             durationMs: track.durationMs, cover: cover)
                return await commitReplacement(audio, trackID: trackID, candidate: candidate, analysis: analysis,
                                               packedURL: packed.url)
            }
        } catch {
            try? FileManager.default.removeItem(at: packed.url)
            Self.log.error("commitVersion: \(String(describing: error), privacy: .public)")
            logFailure(.commit, candidate, error)
            return .failed(.commitFailed)
        }
    }

    /// «yandex:123» → (источник, id); не ключ — nil.
    static func sourceKey(_ key: String?) -> (provider: Provider, providerID: String)? {
        guard let key, let colon = key.firstIndex(of: ":"),
              let provider = Provider(rawValue: String(key[..<colon])) else { return nil }
        let id = String(key[key.index(after: colon)...])
        return id.isEmpty ? nil : (provider, id)
    }

    /// Кандидат уже в библиотеке: обычное сохранение — готово; замена звука — готово, если это и есть источник трека,
    /// иначе отказ (чужой трек не трогаем).
    static func alreadySaved(_ existing: String, replacing: String?) -> DownloadState {
        guard let replacing, existing != replacing else { return .done(trackID: existing) }
        return .failed(.alreadyInLibrary)
    }

    /// Запись замены: текущая версия перечитывается здесь (перепаковка могла успеть раньше) — заменяется она.
    /// Анализ — с того же прохода упаковки, на новую версию.
    /// Старый файл удаляется только после того, как его отпустили (`LibraryStore.audioSwaps`: плеер переключился на
    /// новый — текущий с той же секунды, следующие в движке собраны заново). Не отпустили вовремя — файл остаётся
    /// сиротой для StartupSweep: удалить то, что ещё играет, хуже лишних мегабайт до следующего запуска.
    func commitReplacement(_ audio: ReplacementAudio, trackID: String, candidate: Candidate, analysis: TrackAnalysis?,
                           packedURL: URL) async -> DownloadState {
        let replaced: ReplacedAudio
        do {
            guard let current = try store.audioReplaceTarget(trackID: trackID) else {
                try? FileManager.default.removeItem(at: packedURL)
                return .failed(.trackGone)
            }
            replaced = try store.replaceAudio(trackID: trackID, oldVersionID: current.versionID, with: audio,
                                              keepingOldFile: true)
            if current.kind != .podcast {
                saveAnalysis(analysis, versionID: audio.version.id, trackID: trackID, store: store)
            }
            DebugLog.append("replace \(current.sourceKey) with=\(candidate.id) track=\(trackID) done", paths: store.paths)
        } catch {
            try? FileManager.default.removeItem(at: packedURL)
            logFailure(.commit, candidate, error)
            switch error {
            case LibraryError.sourceTaken: return .failed(.alreadyInLibrary)
            case LibraryError.trackNotFound: return .failed(.trackGone)
            default: return .failed(.commitFailed)
            }
        }
        if await store.audioSwaps.release(replaced) {
            store.removeReplacedFile(replaced)
        } else {
            DebugLog.append("replace track=\(trackID) old=\(replaced.oldRelativePath) still held — left for StartupSweep",
                            paths: store.paths)
        }
        return .done(trackID: trackID)
    }

    /// Остановлено: строка в журнал (где именно), итог .cancelled.
    func cancelled(_ stage: Stage, _ candidate: Candidate) -> DownloadState {
        DebugLog.append("save \(candidate.id) cancelled stage=\(stage.rawValue)", paths: store.paths)
        return .cancelled
    }

    enum Stage: String { case resolve, fetch, pack, cover, commit }

    /// Строка в Documents/Logs/debug.log: стадия и настоящая причина, до сведения к DownloadFailure.
    /// Для FetchError.http пишем статус и хост запроса: полная ссылка googlevideo несёт IP и подпись.
    /// Статус 403 здесь тоже ещё не «защита изменилась»: ссылка привязана к IP (ip=), при VPN он мог смениться.
    func logFailure(_ stage: Stage, _ candidate: Candidate, _ error: Error, host: String? = nil, extra: String? = nil) {
        var parts = ["save \(candidate.id)", "stage=\(stage.rawValue)"]
        if case FetchError.http(let status) = error {
            parts.append("error=http \(status)")
        } else if let urlError = error as? URLError {
            // Только код: в userInfo URLError полная ссылка (у Jamendo — client_id, у googlevideo — IP и подпись).
            parts.append("error=URLError \(urlError.code.rawValue)")
        } else {
            parts.append("error=\(String(reflecting: error))")
        }
        if let host { parts.append("host=\(host)") }
        if let extra { parts.append(extra) }
        DebugLog.append(parts.joined(separator: " "), paths: store.paths)
    }

    /// Миниатюра строки как обложка; откуда она — по хосту ссылки (`CoverSource.forThumbnail`: строка может быть
    /// с YouTube, а файл — с Archive). Ссылки — по очереди (`CoverSource.coverURLs`: у SoundCloud сначала оригинал,
    /// затем 500×500); первая пришедшая — обложка. Не получилось ни с одной — трек без обложки, причина в журнале.
    func fetchCover(_ candidate: Candidate) async -> CoverRecord? {
        guard let thumbnail = candidate.thumbnailURL else { return nil }
        let urls = CoverSource.coverURLs(for: thumbnail)
        for (index, url) in urls.enumerated() {
            let isLast = index == urls.count - 1
            do {
                let (data, response) = try await imageTransport(Self.imageRequest(url))
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    if isLast {
                        Self.log.error("обложка \(candidate.providerID, privacy: .public): HTTP")
                        DebugLog.append("save \(candidate.id) stage=cover error=не HTTP 2xx host=\(url.host() ?? "?")",
                                        paths: store.paths)
                    }
                    continue
                }
                let covers = self.covers
                let source = CoverSource.forThumbnail(url)
                return try await Offload.run { try covers.ingest(data, source: source) }
            } catch {
                if error is CancellationError || Task.isCancelled { return nil }
                if isLast {
                    Self.log.error("обложка \(candidate.providerID, privacy: .public): \(String(describing: error), privacy: .public)")
                    logFailure(.cover, candidate, error)
                }
            }
        }
        return nil
    }

    static func imageRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        return request
    }
}
