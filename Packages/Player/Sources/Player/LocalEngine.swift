import AVFoundation
import CPlayer
import Foundation
import os

/// Обработка элемента в узле движка (план 10b): C-функция куска (RT) и контекст на элемент. Player не знает, что внутри
/// (у эквалайзера — `eq_node_process` и `eq_stream *`). Без обработчика узел ставит только громкость трека.
public struct EngineProcessor: Sendable {
    /// `pl_process_fn`: (ctx, каналы, число каналов, кадры, кадр элемента, флаги). Зовётся в аудиопотоке.
    public typealias Process = pl_process_fn

    public let process: Process
    /// Контекст для элемента: (id трека, громкость трека dB ≤ 0, пик файла dBFS — запас для авто-громкости, nil —
    /// не измерен; частота, каналы). nil — элемент только с громкостью.
    public let makeContext: @Sendable (_ itemID: String, _ gainDB: Double, _ peakDB: Double?, _ sampleRate: Double,
                                       _ channels: Int) -> UnsafeMutableRawPointer?
    /// Освободить контекст (вне аудиопотока, когда рендер его уже не видит).
    public let freeContext: @Sendable (UnsafeMutableRawPointer) -> Void

    public init(process: Process,
                makeContext: @escaping @Sendable (String, Double, Double?, Double, Int) -> UnsafeMutableRawPointer?,
                freeContext: @escaping @Sendable (UnsafeMutableRawPointer) -> Void) {
        self.process = process
        self.makeContext = makeContext
        self.freeContext = freeContext
    }
}

/// Указатель на `pl_state` узла: читается из любого потока (позиция — seqlock в C). Узел живёт столько же, сколько движок.
struct RenderState: @unchecked Sendable {
    let raw: OpaquePointer
}

/// Сохранённые треки без пауз (план 10b): AVAudioEngine → AVAudioPlayerNode → PLRenderUnit (обработка элемента) →
/// [AVAudioUnitTimePitch — план 26: скорость подкастов; на 1× узла в графе нет] → mainMixerNode. Все вызовы
/// AVFoundation — на своей последовательной очереди: главный поток их не ждёт (`player.play` ≈ 16 мс, `engine.stop`
/// ≈ 11 мс, `player.stop` до 36 мс — спайк 10b).
///
/// Подача — свои буферы (`scheduleBuffer`, пул 6 × 16 384 кадра): `scheduleFile`/`scheduleSegment` течёт ≈ 174 КБ на
/// каждый доигранный файл (спайк 10b). Шкала сегментов во времени плеера уходит в узел: он режет буфер на стыке
/// и зовёт обработчик элемента с точным кадром — громкость трека и эквалайзер меняются ровно на стыке.
actor LocalEngine {
    /// Элемент очереди: token — номер постановки (растёт, уникален), trackID — для журнала и обработчика,
    /// peakDB — пик файла (запас по пику для авто-громкости эквалайзера; nil — не измерен).
    struct Item: Sendable, Equatable {
        let token: UInt64
        let trackID: String
        let url: URL
        let gainDB: Double
        let peakDB: Double?
        /// План 19: поток из хранилища байтов; nil — файл библиотеки `url`.
        let stream: StreamTrack?
        /// План 12: переход в этот элемент из предыдущего в плане; nil — стык без паузы.
        var crossfade: Crossfade? = nil

        init(token: UInt64, trackID: String, url: URL, gainDB: Double, peakDB: Double? = nil) {
            self.token = token
            self.trackID = trackID
            self.url = url
            self.gainDB = gainDB
            self.peakDB = peakDB
            stream = nil
        }

        /// Поток: громкость 0 дБ (нормализации нет, как у потока на AVPlayer), пик не измерен.
        init(token: UInt64, trackID: String, stream: StreamTrack) {
            self.token = token
            self.trackID = trackID
            url = stream.entry.fileURL
            gainDB = 0
            peakDB = nil
            self.stream = stream
        }
    }

    enum Event: Sendable, Equatable {
        /// Элемент доиграл (последний буфер прозвучал). next — что звучит следом, nil — больше ничего не поставлено.
        case finished(token: UInt64, next: UInt64?)
        /// Элемент не открылся или перестал читаться: из плана убран, игра идёт со следующего.
        case failed(token: UInt64, PlayerError)
        /// Движок сам встал на паузу или продолжил (прерывание, наушники выдернуты, не поднялся после перенастройки).
        case playback(isPlaying: Bool)
        /// План 19: поток ждёт байт (true) или дождался (false); играть продолжит сам.
        case buffering(token: UInt64, Bool)
        /// План 12: token отдаёт место следующему на exitSeconds (переход по битам); nil — переход снят, играет до
        /// конца. lengthSeconds — длина файла целиком (обрезанный сегмент узел отдаёт как длину элемента).
        case handoff(token: UInt64, exitSeconds: Double?, lengthSeconds: Double)
    }

    /// Позиция по последнему отрисованному буферу узла.
    struct Position: Sendable, Equatable {
        let token: UInt64
        let seconds: Double
        let duration: Double
    }

    static let chunkFrames: AVAudioFrameCount = 16_384
    static let poolSize = 6
    /// Предкрутка декодера после перемотки: читается и выбрасывается. Opus после `framePosition` сходится ≈ 200 мс:
    /// без предкрутки SNR 18 dB, 80 мс — 37 dB, 160 мс — 61–64 dB (спайк 10b).
    static let prerollSeconds = 0.16
    /// Запас до старта: якорь = кадр узла последнего буфера + 0,05 с.
    static let leadSeconds = 0.05
    /// Уход 10 мс + буфер вывода.
    static let fadeWait: TimeInterval = 0.025
    /// План 19: поток стартует и выходит из буферизации, когда скачано подряд на столько секунд вперёд.
    static let readySeconds = 2.0
    static let bufferingPoll: Duration = .milliseconds(100)

    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    nonisolated let render: RenderState
    private let processor: EngineProcessor?
    private let outputVolume: Float
    private let log: @Sendable (String) -> Void

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let unit: AVAudioUnitEffect
    /// План 26: скорость с сохранением тона после обработки элемента; на 1× вне графа (`SpeedStage.wire`).
    private var timePitch = AVAudioUnitTimePitch()
    private var rate = 1.0
    private var format: AVAudioFormat?
    private var attached = false
    private var observers: [NSObjectProtocol] = []

    /// Что поставлено: первый — текущий (или тот, с которого продолжить), дальше — следующие.
    private var planned: [Item] = []
    /// С какого кадра первого начать при следующем старте (пауза, перемотка, перенастройка).
    private var resumeFrame: Int64 = 0
    /// Частота файла первого в плане: перемотка на паузе считает кадр по ней, а не по подключению.
    private var headRate: Double = 48_000
    private var isPlaying = false
    private var resumeAfterInterruption = false
    /// План 19: поток, на котором движок ждёт байт (плеер стоит, resumeFrame записан), и опрос готовности.
    private var buffering: (token: UInt64, track: StreamTrack)?
    private var bufferingWatch: Task<Void, Never>?

    private struct Source {
        let item: Item
        let file: any EngineAudio
        var next: Int64
        /// План 12: обрезан на кадре ухода, пока стоит переход в следующий.
        var end: Int64
        /// План 12: начало элемента смешивается с хвостом уходящего.
        var blend: Blend? = nil
    }

    /// План 12: смесь начала входящего с хвостом уходящего (исполняется в `pump`, на очереди актора).
    private struct Blend {
        let outgoing: Item
        let layout: BlendLayout
        let rate: Double
        /// r: громкость уходящего относительно входящего.
        let relative: Double
        let outPeak: Double
        let inPeak: Double
        let scratch: AVAudioPCMBuffer
        var tail: (any TailSource)?
    }

    /// План 12: уходящий обрезан под переход — кадр ухода и длина файла (для `.handoff`).
    private struct Junction {
        let exitFrame: Int64
        let lengthSeconds: Double
    }

    private var junctions: [UInt64: Junction] = [:]

    private var sources: [Source] = []
    private var segments: [pl_segment] = []
    /// Токены, чьи буферы уже в плеере: их из расписания не вынуть без стопа.
    private var scheduled: Set<UInt64> = []
    private var contexts: [UInt64: UnsafeMutableRawPointer] = [:]
    private var retired: [(ctx: UnsafeMutableRawPointer, version: UInt32)] = []
    private var nextPlayerStart: Int64 = 0
    private var anchor: Int64 = PL_NO_TIME
    /// Сессия расписания: стоп плеера её меняет, колбэки прежней сессии только возвращают буферы.
    private var session = 0
    private var pool: [AVAudioPCMBuffer] = []
    /// Поколение пула: после переподключения старые индексы из колбэков не попадают в новый пул.
    private var poolGeneration = 0
    private var free: [Int] = []
    private let returned = OSAllocatedUnfairLock<[(generation: Int, index: Int)]>(initialState: [])
    private var rendersAtStart: UInt64 = 0

    init(processor: EngineProcessor?, outputVolume: Float = 1, log: @escaping @Sendable (String) -> Void) {
        queue = DispatchSerialQueue(label: "plastinka.engine", qos: .userInitiated)
        (events, continuation) = AsyncStream.makeStream(of: Event.self)
        self.processor = processor
        self.outputVolume = outputVolume
        self.log = log
        PLRenderUnit.registerOnce()
        unit = AVAudioUnitEffect(audioComponentDescription: PLRenderUnit.componentDescription())
        // swiftlint:disable:next force_cast
        let state = (unit.auAudioUnit as! PLRenderUnit).state
        render = RenderState(raw: state)
        if let processor { pl_state_set_process(state, processor.process) }
        SpeedStage.apply(rate, to: timePitch)
    }

    // MARK: - Команды

    /// Поставить items (первый — текущий) и играть первый с seconds (или встать на паузу там же).
    /// Возвращает длительность первого по файлу. Первый не открылся — PlayerError, план пуст.
    /// Не открылись следующие — событие `.failed` у каждого, их в плане нет.
    /// rate (план 26) — скорость первого: подкаст — выбранная, музыка — 1 (узла скорости в графе нет); nil — прежняя.
    func play(_ items: [Item], from seconds: Double, autoplay: Bool, rate speed: Double? = nil) throws(PlayerError)
        -> Double {
        observeOnce()
        endBuffering()
        stopPlayer(fade: isPlaying)
        planned = []
        isPlaying = false
        if let speed { retune(speed) }
        guard let first = items.first else { return 0 }
        let file = try open(first)
        planned = items
        let rate = file.processingFormat.sampleRate
        headRate = rate
        resumeFrame = min(max(0, Int64((seconds * rate).rounded())), max(0, file.length - 1))
        if autoplay {
            startPlanned(firstFile: file)
        } else {
            engine.pause()
        }
        return Double(file.length) / rate
    }

    /// Следующие после current заменить на items (перемешивание, повтор, удаление, дописывание). Общее начало
    /// не трогается. Если заменяемые уже в плеере (последние ≈ 2 с текущего) — перезапуск текущего с той же точки.
    /// current уже доиграл — ничего: PlayerEngine получит `.finished` и попросит заново.
    func setUpcoming(after current: UInt64, _ items: [Item]) {
        guard let head = planned.first, head.token == current else { return }
        let old = Array(planned.dropFirst())
        // План 12: у того же элемента сменился только переход, а переложить его уже нельзя без перезапуска (входящий в
        // плеере или уходящий дочитан до кадра ухода) — переход остаётся прежним.
        let items = items.enumerated().map { k, item in
            guard k < old.count, old[k].token == item.token, old[k] != item,
                  frozen(old[k], after: k == 0 ? head.token : old[k - 1].token) else { return item }
            return old[k]
        }
        let keep = zip(old, items).prefix { $0 == $1 }.count
        guard keep < old.count || keep < items.count else { return }
        planned = [head] + items
        guard isPlaying else { return }
        let dropping = Set(old[keep...].map(\.token))
        guard scheduled.isDisjoint(with: dropping) else {
            restartHere()
            return
        }
        closeTails(sources.filter { dropping.contains($0.item.token) })
        sources.removeAll { dropping.contains($0.item.token) }
        segments.removeAll { dropping.contains($0.token) }
        let before = keep == 0 ? head.token : items[keep - 1].token
        // План 12: уходящий был обрезан под переход в убранный элемент — вернуть ему конец файла.
        guard untruncate(before) else {
            restartHere()
            return
        }
        nextPlayerStart = segments.last.map { $0.player_start + $0.frames } ?? 0
        let v = publish()
        for t in dropping { retire(t, version: v) }
        // Дописать новые, если перед ними расписание не оборвано (другой формат ставится после стыка).
        if segments.last?.token == before { enqueueFollowing(items[keep...]) }
        publish()                                 // план 12: новые сегменты и обрезка уходящего — узлу сразу
        pump()
    }

    func pause() {
        if buffering != nil {
            endBuffering()                    // resumeFrame уже записан при входе в буферизацию
            return
        }
        guard isPlaying else { return }
        resumeFrame = headFrame()
        stopPlayer(fade: true)
        isPlaying = false
        engine.pause()
    }

    func resume() {
        guard !isPlaying, buffering == nil, !planned.isEmpty else { return }
        reopenAndStart()
    }

    /// Перемотка текущего на seconds (на паузе — только запомнить).
    func seek(to seconds: Double) {
        guard !planned.isEmpty else { return }
        resumeFrame = max(0, Int64((seconds * headRate).rounded()))
        if buffering != nil {
            // Перемотка во время буферизации: ждать уже байты новой точки (startPlanned перефокусирует запись).
            endBuffering()
            reopenAndStart()
            return
        }
        guard isPlaying else { return }
        stopPlayer(fade: true)
        reopenAndStart()
    }

    /// План 26: скорость (подкаст — выбранная, музыка — 1×, узла в графе нет). Играет — короткая пауза и продолжение с
    /// той же точки: движок стартует заново и якорь берётся со свежего кадра узла, шкала плеера не рвётся сменой графа.
    func setRate(_ newRate: Double) {
        guard SpeedStage.clamped(newRate) != rate else { return }
        guard isPlaying else {
            retune(newRate)
            return
        }
        resumeFrame = headFrame()
        stopPlayer(fade: true)
        isPlaying = false
        retune(newRate)
        reopenAndStart()
    }

    /// Новая скорость — только на остановленном движке: смена графа меняет шкалу времени узлов над хвостом (плеер,
    /// узел обработки), а старт (`startPlanned` → `configure`) снова запускает движок и берёт якорь со свежего кадра.
    /// Остаток прежней скорости внутри узла сбрасывается. Формата ещё нет — граф соберёт `configure`.
    private func retune(_ newRate: Double) {
        let newRate = SpeedStage.clamped(newRate)
        guard newRate != rate else { return }
        rate = newRate
        if engine.isRunning { engine.pause() }
        timePitch.reset()
        if let format {
            SpeedStage.wire(engine, from: unit, through: timePitch, rate: rate, format: format)
        } else {
            SpeedStage.apply(rate, to: timePitch)
        }
    }

    /// Для тестов: скорость и есть ли узел скорости в графе (на 1× — нет).
    var speed: (rate: Double, wired: Bool) { (rate, SpeedStage.isWired(timePitch, in: engine)) }

    func stop() {
        endBuffering()
        stopPlayer(fade: isPlaying)
        planned = []
        isPlaying = false
        resumeAfterInterruption = false
        engine.pause()
    }

    /// Последний отрисованный буфер: токен, секунды элемента, длительность элемента. nil — ещё ничего не звучало.
    nonisolated func position() -> Position? {
        var p = pl_position()
        guard pl_position_read(render.raw, &p), p.token != 0, p.sample_rate > 0 else { return nil }
        return Position(token: p.token, seconds: Double(p.item_frame) / p.sample_rate,
                        duration: Double(p.item_frames) / p.sample_rate)
    }

    /// Для тестов: живые контексты обработчика (созданные и ещё не освобождённые) и токены плана.
    var liveContexts: Int { contexts.count + retired.count }
    var plannedTokens: [UInt64] { planned.map(\.token) }
    /// Для тестов: файлы плана по порядку (текущий первым) и сколько файлов сейчас открыто для подачи.
    var plannedURLs: [URL] { planned.map(\.url) }
    var openURLs: [URL] { sources.map(\.item.url) }
    /// План 12, для тестов: переходы плана и кадры ухода обрезанных уходящих.
    var plannedFades: [Crossfade?] { planned.map(\.crossfade) }
    var junctionFrames: [UInt64: Int64] { junctions.mapValues(\.exitFrame) }

    // MARK: - Расписание

    /// Кадр первого в плане, с которого продолжить: звучит — позиция узла; поставлен, но не звучал — его начало.
    private func headFrame() -> Int64 {
        guard let head = planned.first else { return 0 }
        var p = pl_position()
        if pl_position_read(render.raw, &p), p.token == head.token { return p.item_frame }
        if let s = segments.first(where: { $0.token == head.token }) { return s.item_offset }
        return resumeFrame
    }

    private func restartHere() {
        resumeFrame = headFrame()
        stopPlayer(fade: true)
        reopenAndStart()
    }

    /// Старт плана с resumeFrame первого. Файлы открываются заново (после паузы и перенастройки — свежие).
    /// Первый не открылся — `.failed`, следующий с начала. Ничего не открылось — пауза.
    private func reopenAndStart() {
        while let first = planned.first {
            do {
                let file = try open(first)
                startPlanned(firstFile: file)
                return
            } catch {
                continuation.yield(.failed(token: first.token, error))
                planned.removeFirst()
                resumeFrame = 0
            }
        }
        isPlaying = false
        engine.pause()
        continuation.yield(.playback(isPlaying: false))
    }

    /// planned[0] с resumeFrame, следующие — подряд, пока формат тот же; якорь и старт плеера.
    private func startPlanned(firstFile: any EngineAudio) {
        guard let first = planned.first else { return }
        if let track = first.stream {
            // План 19: байт на `readySeconds` от точки нет — не стартовать, а ждать их («буферизация»).
            let frame = min(resumeFrame, max(0, firstFile.length - 1))
            if !track.isReady(fromFrame: frame, seconds: Self.readySeconds) {
                track.focus(atFrame: frame)
                enterBuffering(first.token, track)
                return
            }
        }
        headRate = firstFile.processingFormat.sampleRate
        do {
            try configure(for: firstFile.processingFormat)
        } catch {
            log("engine: старт \(error)")
            isPlaying = false
            continuation.yield(.playback(isPlaying: false))
            return
        }
        enqueue(first, file: firstFile, from: min(resumeFrame, max(0, firstFile.length - 1)))
        enqueueFollowing(planned.dropFirst())
        pump()
        startPlayer(head: first.token)
    }

    /// Поставить items за последним сегментом, пока формат тот же. Не открылся — `.failed`, из плана вон.
    private func enqueueFollowing(_ items: ArraySlice<Item>) {
        for item in items {
            do {
                let file = try open(item)
                guard sameFormat(file.processingFormat) else { return }   // после стыка, с переподключением
                if let blend = junction(into: item, file: file) {
                    enqueue(item, file: file, from: blend.layout.entryFrame, blend: blend)   // план 12
                } else {
                    enqueue(item, file: file, from: 0)
                }
            } catch {
                continuation.yield(.failed(token: item.token, error))
                planned.removeAll { $0.token == item.token }
            }
        }
    }

    private func open(_ item: Item) throws(PlayerError) -> any EngineAudio {
        if let track = item.stream {
            // План 19: поток — байты хранилища через свой декодер; голова уже разобрана (`StreamTrack.open`).
            do {
                return try StreamAudio(track)
            } catch {
                log("engine: поток \(item.trackID) \(error)")
                throw .streamFailed(id: item.trackID, network: false)
            }
        }
        guard FileManager.default.fileExists(atPath: item.url.path(percentEncoded: false)) else {
            throw .missingFile(trackID: item.trackID)
        }
        do {
            return try AVAudioFile(forReading: item.url)
        } catch {
            log("engine: открыть \(item.trackID) \(error)")
            throw .unplayable(trackID: item.trackID)
        }
    }

    private func sameFormat(_ f: AVAudioFormat) -> Bool {
        guard let format else { return false }
        return format.sampleRate == f.sampleRate && format.channelCount == f.channelCount
    }

    /// Подключение под формат элемента: тот же — ничего; другой — стоп движка, player → узел → микшер заново, пул заново.
    private func configure(for fileFormat: AVAudioFormat) throws {
        guard let target = AVAudioFormat(standardFormatWithSampleRate: fileFormat.sampleRate,
                                         channels: fileFormat.channelCount) else {
            throw PlayerError.unplayable(trackID: "format")
        }
        if !attached {
            engine.attach(player)
            engine.attach(unit)
            engine.attach(timePitch)
            engine.mainMixerNode.outputVolume = outputVolume
            attached = true
        }
        if !sameFormat(target) {
            // После паузы граф всё ещё подготовлен. Полностью остановить его перед сменой формата шин.
            engine.stop()
            reclaim(force: true)
            engine.connect(player, to: unit, format: target)
            SpeedStage.wire(engine, from: unit, through: timePitch, rate: rate, format: target)   // план 26
            format = target
            pool = []
            free = []
            poolGeneration += 1
        }
        if !engine.isRunning {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            rendersAtStart = pl_render_count(render.raw)
            try engine.start()
            waitForRender()
        }
    }

    /// Первый рендер после старта движка: якорь — только из свежего кадра узла (после перезапуска
    /// `player.lastRenderTime` бывает старой шкалы — тогда якорь в прошлом и всё «до якоря» молчит; спайк 10b).
    private func waitForRender() {
        let deadline = Date().addingTimeInterval(0.5)
        while pl_render_count(render.raw) <= rendersAtStart, Date() < deadline { usleep(1_000) }
    }

    private func enqueue(_ item: Item, file: any EngineAudio, from frame: Int64, blend: Blend? = nil) {
        var ctx: UnsafeMutableRawPointer?
        if let processor {
            ctx = processor.makeContext(item.trackID, min(0, item.gainDB), item.peakDB, file.processingFormat.sampleRate,
                                        Int(file.processingFormat.channelCount))
            if let ctx { contexts[item.token] = ctx } else { log("engine: без обработки \(item.trackID)") }
        }
        if !file.needsPreroll {
            file.framePosition = frame            // поток: свой Cue и предкрутка (StreamAudio), байты — сюда
        } else if frame > 0 {
            // Предкрутка декодера: 160 мс до кадра читаются и выбрасываются — звук с кадра чистый сразу.
            let start = max(0, frame - Int64(Self.prerollSeconds * file.processingFormat.sampleRate))
            file.framePosition = start
            if frame > start, let scratch = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                               frameCapacity: AVAudioFrameCount(frame - start)) {
                try? file.read(into: scratch, frameCount: AVAudioFrameCount(frame - start))
            }
            file.framePosition = frame
        }
        let frames = file.length - frame
        segments.append(pl_segment(token: item.token, player_start: nextPlayerStart, frames: frames, item_offset: frame,
                                   gain: PlayerEngine.volume(forGainDB: item.gainDB), ctx: ctx))
        nextPlayerStart += frames
        sources.append(Source(item: item, file: file, next: frame, end: file.length, blend: blend))
    }

    /// Дочитать: каждый свободный буфер пула — следующий кусок первого источника. Последний кусок элемента —
    /// с колбэком «прозвучал» (`.dataPlayedBack`): из него событие `.finished`.
    private func pump() {
        guard let format else { return }
        if pool.isEmpty {
            pool = (0..<Self.poolSize).compactMap { _ in
                AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames)
            }
            free = Array(pool.indices)
        }
        let generation = poolGeneration
        free += returned.withLock { r in
            defer { r = [] }
            return r.filter { $0.generation == generation }.map(\.index)
        }
        var starved: (token: UInt64, track: StreamTrack)?
        while let source = sources.first, let index = free.popLast() {
            let buffer = pool[index]
            let n = AVAudioFrameCount(min(Int64(Self.chunkFrames), source.end - source.next))
            do {
                try source.file.read(into: buffer, frameCount: n)
            } catch {
                log("engine: чтение \(source.item.trackID) \(error)")
                buffer.frameLength = 0
            }
            if buffer.frameLength == 0, source.file.isStarved, let track = source.item.stream, track.failure == nil {
                // План 19: байт потока ещё нет — не сбой; ждём их, пока плееру есть что играть (решение 3).
                free.append(index)
                starved = (source.item.token, track)
                break
            }
            guard buffer.frameLength > 0 else {
                // Файл оборвался раньше длины (поток — не докачался после повторов): остаток пропускаем —
                // перезапуск с того, что звучит, без него.
                free.append(index)
                continuation.yield(.failed(token: source.item.token, Self.readFailure(source.item)))
                planned.removeAll { $0.token == source.item.token }
                restartHere()
                return
            }
            if sources[0].blend != nil { mixTail(into: buffer) }     // план 12: начало входящего — с хвостом уходящего
            sources[0].next += Int64(buffer.frameLength)
            let last = sources[0].next >= sources[0].end
            if last { closeTails(CollectionOfOne(sources.removeFirst())) }
            let token = source.item.token
            scheduled.insert(token)
            let session = self.session
            let returned = self.returned
            player.scheduleBuffer(buffer, at: nil, options: [],
                                  completionCallbackType: last ? .dataPlayedBack : .dataConsumed) {
                @Sendable [weak self] _ in
                returned.withLock { $0.append((generation, index)) }
                Task { await self?.bufferDone(token: token, last: last, session: session) }
            }
        }
        // Плееру осталось ≤ 1 буфера (≈ 0,34 с), а байт нет — мягкая пауза «буферизация» до их прихода.
        if let starved, isPlaying, pool.count - free.count <= 1 { enterBuffering(starved.token, starved.track) }
    }

    private func bufferDone(token: UInt64, last: Bool, session: Int) {
        guard session == self.session else {
            if isPlaying { pump() }               // буфер прежней сессии вернулся в пул
            return
        }
        if last {
            planned.removeAll { $0.token == token }
            scheduled.remove(token)
            junctions[token] = nil                // план 12: уходящий доиграл до кадра ухода — дальше звучит входящий
            if let i = segments.firstIndex(where: { $0.token == token }) {
                segments.remove(at: i)
                retire(token, version: publish())
            }
            let next = planned.first.flatMap { head in segments.contains { $0.token == head.token } ? head.token : nil }
            if next == nil, !planned.isEmpty {
                // Следующий другого формата: переподключение и старт с начала (пауза только на смене формата).
                resumeFrame = 0
                stopPlayer(fade: false)
                reopenAndStart()
            } else if planned.isEmpty {
                isPlaying = false
                stopPlayer(fade: false)
                engine.pause()
            }
            continuation.yield(.finished(token: token, next: isPlaying ? planned.first?.token : nil))
        }
        reclaim(force: false)
        if isPlaying { pump() }
    }

    private func startPlayer(head: UInt64) {
        let rate = format?.sampleRate ?? 48_000
        var p = pl_position()
        _ = pl_position_read(render.raw, &p)
        anchor = Int64(p.node_time) + Int64(Self.leadSeconds * rate)
        let version = publish()
        player.play(at: AVAudioTime(sampleTime: anchor, atRate: rate))
        isPlaying = true
        waitForPosition(token: head, version: version)
    }

    /// Дождаться первого буфера новой шкалы с первым элементом (≈ lead + буфер вывода): позиция после
    /// старта и перемотки сразу честная. Не дольше 0,3 с.
    private func waitForPosition(token: UInt64, version: UInt32) {
        let deadline = Date().addingTimeInterval(0.3)
        var p = pl_position()
        while Date() < deadline {
            if pl_position_read(render.raw, &p), p.version >= version, p.token == token, p.player_frame > 0 { return }
            usleep(2_000)
        }
    }

    /// Стоп плеера: уход (если звучит), стоп, шкала пустеет, контексты — в освобождение.
    private func stopPlayer(fade: Bool) {
        if fade {
            pl_fade_out(render.raw)
            Thread.sleep(forTimeInterval: Self.fadeWait)
        }
        session += 1
        player.stop()
        closeTails(sources)
        sources = []
        scheduled = []
        clearJunctions()
        anchor = PL_NO_TIME
        let tokens = segments.map(\.token)
        segments = []
        nextPlayerStart = 0
        let v = publish()
        for t in tokens { retire(t, version: v) }
        if !engine.isRunning { reclaim(force: true) }
    }

    @discardableResult
    private func publish() -> UInt32 {
        var t = pl_timeline()
        t.anchor_node = anchor
        t.count = UInt32(min(segments.count, Int(PL_MAX_SEGMENTS)))
        withUnsafeMutablePointer(to: &t.seg) { tuple in
            tuple.withMemoryRebound(to: pl_segment.self, capacity: Int(PL_MAX_SEGMENTS)) { p in
                for (i, s) in segments.prefix(Int(PL_MAX_SEGMENTS)).enumerated() { p[i] = s }
            }
        }
        return pl_publish(render.raw, &t)
    }

    private func retire(_ token: UInt64, version: UInt32) {
        guard let ctx = contexts.removeValue(forKey: token) else { return }
        retired.append((ctx, version))
    }

    /// Контекст свободен, когда рендер закончил буфер со шкалой без него (или движок стоит).
    private func reclaim(force: Bool) {
        guard let processor else { return }
        let ack = pl_acknowledged(render.raw)
        let running = engine.isRunning
        retired.removeAll { entry in
            guard force || !running || ack >= entry.version else { return false }
            processor.freeContext(entry.ctx)
            return true
        }
    }

    // MARK: - Переходы по битам (план 12)

    /// Переход в item: уходящий (последний источник и сегмент — элемент перед item) обрезается на кадре ухода, начало
    /// item смешивается с его хвостом. nil — перехода нет или он не исполним, и звучит обычный стык: уходящий уже
    /// дочитан за кадр ухода (перемотали за него), хвост длиннее уходящего, наложение длиннее входящего, поток скачан
    /// не целиком, наложение прошлого перехода в уходящего ещё не кончилось.
    private func junction(into item: Item, file: any EngineAudio) -> Blend? {
        guard let fade = item.crossfade, let format, let s = sources.indices.last, let g = segments.indices.last,
              segments[g].token == sources[s].item.token,
              let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.chunkFrames) else { return nil }
        let outgoing = sources[s]
        let layout = BlendMath.layout(fade, sampleRate: format.sampleRate)
        guard layout.overlapFrames > 0, layout.exitFrame > outgoing.next,
              layout.exitFrame + layout.tailFrames <= outgoing.file.length,
              layout.entryFrame + layout.overlapFrames <= file.length,
              outgoing.item.isWhole, item.isWhole else { return nil }
        if let previous = outgoing.blend,
           layout.exitFrame < previous.layout.entryFrame + previous.layout.overlapFrames { return nil }
        sources[s].end = layout.exitFrame
        segments[g].frames = layout.exitFrame - segments[g].item_offset
        nextPlayerStart = segments[g].player_start + segments[g].frames
        let length = Double(outgoing.file.length) / format.sampleRate
        junctions[outgoing.item.token] = Junction(exitFrame: layout.exitFrame, lengthSeconds: length)
        continuation.yield(.handoff(token: outgoing.item.token, exitSeconds: Double(layout.exitFrame) / format.sampleRate,
                                    lengthSeconds: length))
        return Blend(outgoing: outgoing.item, layout: layout, rate: fade.outgoingRate,
                     relative: BlendMath.relativeGain(outgoingDB: outgoing.item.gainDB, incomingDB: item.gainDB),
                     outPeak: BlendMath.linearPeak(peakDB: outgoing.item.peakDB, gainDB: outgoing.item.gainDB),
                     inPeak: BlendMath.linearPeak(peakDB: item.peakDB, gainDB: item.gainDB), scratch: scratch,
                     tail: nil)
    }

    /// Кусок входящего в наложении (`sources[0]`, кадры с `next`) — смешать с хвостом уходящего. Хвост открывается
    /// на первом куске (≈ 2 с до кадра ухода), снимается с последним.
    private func mixTail(into buffer: AVAudioPCMBuffer) {
        guard var blend = sources[0].blend else { return }
        let j = sources[0].next - blend.layout.entryFrame
        let count = Int(min(Int64(buffer.frameLength), blend.layout.overlapFrames - j))
        guard j >= 0, count > 0 else {
            blend.tail?.close()
            sources[0].blend = nil
            return
        }
        if blend.tail == nil { blend.tail = makeTail(blend) }
        blend.tail?.read(into: blend.scratch, count: count)
        if let input = buffer.floatChannelData, let tail = blend.scratch.floatChannelData {
            let tailChannels = Int(blend.scratch.format.channelCount)
            for ch in 0..<Int(buffer.format.channelCount) {
                BlendMath.mix(input[ch], tail: tail[min(ch, tailChannels - 1)], count: count, from: j,
                              length: blend.layout.overlapFrames, relative: blend.relative, inPeak: blend.inPeak,
                              outPeak: blend.outPeak)
            }
        }
        if j + Int64(count) >= blend.layout.overlapFrames {
            blend.tail?.close()                   // наложение кончилось: запись потока и растяжитель — отпустить сейчас
            sources[0].blend = nil
        } else {
            sources[0].blend = blend
        }
    }

    /// Хвосты снимаемых источников — закрыть сейчас (TailPin отпускает запись потока): стоп, пауза, перемотка,
    /// перенастройка, правка очереди.
    private func closeTails<S: Sequence>(_ removed: S) where S.Element == Source {
        for source in removed { source.blend?.tail?.close() }
    }

    /// Хвост уходящего — второй читатель его файла (или потока) с кадра ухода, с подгонкой — через растяжитель.
    /// Не открылся — тишина (входящий входит по своей кривой); растяжитель не поднялся — без растяжения.
    private func makeTail(_ blend: Blend) -> any TailSource {
        let file: any EngineAudio
        do {
            file = try open(blend.outgoing)
        } catch {
            log("engine: хвост \(blend.outgoing.trackID) не открылся: \(error)")
            return SilentTail()
        }
        let pin = TailPin(blend.outgoing)
        guard blend.rate != 1 else { return DirectTail(file: file, from: blend.layout.exitFrame, pin: pin) }
        do {
            return try TimePitchTail(file: file, exit: blend.layout.exitFrame, rate: blend.rate, pin: pin)
        } catch {
            log("engine: растяжитель \(blend.outgoing.trackID) не поднялся: \(error)")
            return DirectTail(file: file, from: blend.layout.exitFrame, pin: pin)
        }
    }

    /// Переход в item нельзя переложить без перезапуска: его буферы уже в плеере, или уходящий перед ним обрезан и
    /// дочитан до кадра ухода.
    private func frozen(_ item: Item, after previous: UInt64) -> Bool {
        scheduled.contains(item.token)
            || (junctions[previous] != nil && !sources.contains { $0.item.token == previous })
    }

    /// Снять обрезку token: источник и сегмент — снова до конца файла. Не обрезан — true. false — источник уже
    /// дочитан до кадра ухода: остаток файла не поставить без перезапуска.
    private func untruncate(_ token: UInt64) -> Bool {
        guard let junction = junctions.removeValue(forKey: token) else { return true }
        continuation.yield(.handoff(token: token, exitSeconds: nil, lengthSeconds: junction.lengthSeconds))
        guard let s = sources.firstIndex(where: { $0.item.token == token }),
              let g = segments.firstIndex(where: { $0.token == token }) else { return false }
        sources[s].end = sources[s].file.length
        segments[g].frames = sources[s].end - segments[g].item_offset
        return true
    }

    /// Шкала снята (стоп плеера, перенастройка): обрезок больше нет — PlayerEngine узнаёт, что уходов нет.
    /// Старт кладёт их заново (`enqueueFollowing`).
    private func clearJunctions() {
        for (token, junction) in junctions.sorted(by: { $0.key < $1.key }) {
            continuation.yield(.handoff(token: token, exitSeconds: nil, lengthSeconds: junction.lengthSeconds))
        }
        junctions = [:]
    }

    // MARK: - Буферизация (план 19)

    /// Чем кончился обрыв чтения: у потока — сеть (байты не пришли после повторов) или сам поток; у файла — битый.
    private static func readFailure(_ item: Item) -> PlayerError {
        guard let failure = item.stream?.failure else { return .unplayable(trackID: item.trackID) }
        return .streamFailed(id: item.trackID, network: failure != .badRange && failure != .disk)
    }

    /// Поток голоден: тот же стоп, что у паузы (уход 10 мс, кадр — в resumeFrame), и опрос готовности.
    private func enterBuffering(_ token: UInt64, _ track: StreamTrack) {
        if isPlaying {
            resumeFrame = headFrame()
            stopPlayer(fade: true)
            isPlaying = false
            engine.pause()
        }
        guard buffering?.token != token else { return }
        buffering = (token, track)
        log("engine: буферизация \(token)")
        continuation.yield(.buffering(token: token, true))
        bufferingWatch?.cancel()
        bufferingWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: LocalEngine.bufferingPoll)
                guard let engine = self else { return }
                if await engine.pollBuffering() { return }
            }
        }
    }

    /// Байты пришли — играть с того же места. Поток упал после повторов или убран из плана — дальше без него.
    /// true — буферизация кончилась.
    private func pollBuffering() -> Bool {
        guard let b = buffering else { return true }
        guard let item = planned.first(where: { $0.token == b.token }) else {
            endBuffering()
            reopenAndStart()
            return true
        }
        let isHead = planned.first?.token == b.token
        if b.track.failure != nil {
            endBuffering()
            continuation.yield(.failed(token: b.token, Self.readFailure(item)))
            planned.removeAll { $0.token == b.token }
            if isHead { resumeFrame = 0 }
            reopenAndStart()
            return true
        }
        guard b.track.isReady(fromFrame: isHead ? resumeFrame : 0, seconds: Self.readySeconds) else { return false }
        endBuffering()
        reopenAndStart()
        return true
    }

    private func endBuffering() {
        guard let b = buffering else { return }
        buffering = nil
        bufferingWatch?.cancel()
        bufferingWatch = nil
        continuation.yield(.buffering(token: b.token, false))
    }

    // MARK: - Жизнь движка

    private func observeOnce() {
        guard observers.isEmpty else { return }
        // Смена выхода с другим форматом (наушники ↔ динамик, AirPods): движок остановился сам — подключить заново
        // и продолжить с той же точки, если играл.
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { @Sendable [weak self] _ in
            Task { await self?.configurationChanged() }
        })
        #if os(iOS)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: nil) { @Sendable [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = raw.flatMap(AVAudioSession.InterruptionType.init) == .began
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
            Task { await self?.interruption(began: began, shouldResume: resume) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: nil) { @Sendable [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard raw.flatMap(AVAudioSession.RouteChangeReason.init) == .oldDeviceUnavailable else { return }
            Task { await self?.outputLost() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: nil) { @Sendable [weak self] _ in
            Task { await self?.mediaServicesReset() }
        })
        #endif
    }

    /// Звонок, будильник, Siri: система остановила движок. Кончилось с «можно продолжить» — продолжаем.
    func interruption(began: Bool, shouldResume: Bool) {
        if began {
            resumeAfterInterruption = isPlaying || buffering != nil
            guard resumeAfterInterruption else { return }
            pause()
            continuation.yield(.playback(isPlaying: false))
        } else if resumeAfterInterruption {
            resumeAfterInterruption = false
            guard shouldResume else { return }
            resume()
            continuation.yield(.playback(isPlaying: isPlaying))
        }
    }

    /// Наушники выдернуты (или Bluetooth пропал): пауза, как у AVPlayer, — не играть вслух в динамик.
    func outputLost() {
        guard isPlaying || buffering != nil else { return }
        pause()
        continuation.yield(.playback(isPlaying: false))
    }

    func configurationChanged() {
        let wasPlaying = isPlaying
        // На паузе resumeFrame уже записан (пауза или перемотка на паузе) — позиция узла там старая.
        if wasPlaying { resumeFrame = headFrame() }
        session += 1
        player.stop()
        closeTails(sources)
        sources = []
        scheduled = []
        segments = []
        clearJunctions()
        anchor = PL_NO_TIME
        nextPlayerStart = 0
        publish()
        reclaim(force: true)
        format = nil                              // подключить заново под элемент
        pool = []
        poolGeneration += 1
        isPlaying = false
        log("engine: смена конфигурации, играл=\(wasPlaying)")
        if wasPlaying { reopenAndStart() }
    }

    /// Медиасервисы перезапущены: AVAudioEngine и плеер заново (наш узел в процессе — тот же).
    private func mediaServicesReset() {
        let wasPlaying = isPlaying
        if wasPlaying { resumeFrame = headFrame() }
        session += 1
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        engine.stop()
        engine.detach(unit)
        engine.detach(timePitch)
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        timePitch = AVAudioUnitTimePitch()
        SpeedStage.apply(rate, to: timePitch)
        attached = false
        format = nil
        pool = []
        poolGeneration += 1
        closeTails(sources)
        sources = []
        scheduled = []
        segments = []
        clearJunctions()
        anchor = PL_NO_TIME
        nextPlayerStart = 0
        publish()
        reclaim(force: true)
        isPlaying = false
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setPreferredIOBufferDuration(0.023)
        #endif
        observeOnce()
        log("engine: медиасервисы перезапущены, играл=\(wasPlaying)")
        if wasPlaying { reopenAndStart() } else if buffering == nil { continuation.yield(.playback(isPlaying: false)) }
    }
}
