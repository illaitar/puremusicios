import AVFoundation
import Equalizer
import LiveCover
import Player
import Presentation
import QuartzCore
import Settings
import SwiftUI
import UIKit

extension SettingsKey where Value == LiveCoverSettings {
    /// «Живая обложка» (план 11). По умолчанию включена: «Дыхание», 0,5, весь звук, без тряски, фон в такт.
    static var liveCover: Self { .init("player.liveCover", default: .standard) }
}

extension View {
    /// «Живая обложка» на квадрате обложки «Сейчас играет»: масштаб, тряска, ореол, круги, полосы «Спектра», лента
    /// «Волны», поле «Ауры», свечение фона. tint — цвет обложки (если в настройках цвет «Из обложки»);
    /// trackID — трек библиотеки (его доли из анализа); у потока — nil.
    func liveCover(tint: Color, trackID: String?) -> some View {
        modifier(LiveCoverEffect(tint: tint, trackID: trackID))
    }
}

/// Движется только под настоящий сигнал (`LiveCoverEngine`): нет его — обложка стоит. Кадры экрана идут, только пока
/// обложка на виду, приложение активно, музыка играет, «живая обложка» включена и нет энергосбережения; без сигнала —
/// проверка дважды в секунду вместо каждого кадра. Измерители обложка держит ровно на это время (счёт владельцев: карточка
/// «Моя волна» держит их за себя, никто не выключает их за другого).
/// «Винил»: обложка — круглая пластинка с бороздками и отверстием; крутится вместе с позицией трека, на паузе стоит под
/// последним углом; блик на пластинке не крутится — так видно вращение.
/// Цвет эффекта — из обложки или из палитры настроек; «Аура» из обложки — размытая копия самой обложки и пятна её цвета.
struct LiveCoverEffect: ViewModifier {
    let tint: Color
    let trackID: String?
    @Environment(AppModel.self) private var app
    @Environment(EQController.self) private var eq
    @Environment(SettingsStore.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.coverScene) private var scene
    @State private var engine = LiveCoverEngine()
    @State private var onScreen = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var idle = false

    func body(content: Content) -> some View {
        let config = settings[.liveCover]
        let player = app.player
        let active = config.isOn && onScreen && scenePhase == .active && player.isPlaying && !lowPower
        let disc = config.isOn && config.style == .vinyl
        let color = config.tint.rgb.map { Color(red: $0.red, green: $0.green, blue: $0.blue) } ?? tint
        let auraColors = Self.auraColors(config.tint, scene: scene)
        TimelineView(.animation(minimumInterval: idle ? 0.5 : 1.0 / 60, paused: !active)) { context in
            let pose = active
                ? engine.pose(at: context.date, player: player, settings: config, reduceMotion: reduceMotion)
                : engine.restPose(settings: config, reduceMotion: reduceMotion)
            content
                .modifier(VinylShape(isOn: disc))
                .overlay {
                    if !pose.wave.isEmpty { LiveCoverWave(samples: pose.wave, shift: pose.waveShift, tint: color) }
                }
                .scaleEffect(pose.scale)
                // Угол не анимируется при смене «играет/стоит»: 359° → 1° иначе прокрутился бы назад почти на оборот.
                .animation(nil) { $0.rotationEffect(.degrees(pose.rotation)) }
                .overlay { if disc { VinylSheen() } }
                .modifier(VinylShadow(isOn: disc))
                .offset(x: pose.offsetX, y: pose.offsetY)
                .background { LiveCoverGlow(pose: pose, tint: color, disc: disc) }
                .background {
                    if pose.aura > 0 {
                        LiveCoverAura(cover: content, showsCover: config.tint == .cover, colors: auraColors,
                                      strength: pose.aura, phase: pose.auraPhase)
                    }
                }
        }
        .animation(.easeOut(duration: 0.35), value: active)
        .onAppear {
            onScreen = true
            engine.attach(meter: player.levelMeter, eqMeters: eq.meters)
        }
        .onDisappear {
            onScreen = false
            engine.listen(false)
        }
        .onChange(of: active, initial: true) { _, on in
            engine.listen(on)
            if !on { idle = false }
        }
        .task(id: TimelineRequest(trackID: trackID, isActive: active)) {
            engine.setTimeline(nil)
            guard active, let trackID else { return }
            let timeline = await app.liveTimeline(trackID: trackID)
            if !Task.isCancelled { engine.setTimeline(timeline) }
        }
        .task(id: active) {
            // Без сигнала (поток мимо своего движка и без эквалайзера) — не гонять кадры зря.
            guard active else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                let quiet = engine.signal == .none
                if idle != quiet { idle = quiet }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private struct TimelineRequest: Equatable {
        let trackID: String?
        let isActive: Bool
    }

    /// Пятна «Ауры»: оттенки цвета обложки (сцена «Сейчас играет») или выбранного цвета палитры.
    private static func auraColors(_ tint: LiveCoverSettings.Tint, scene: CoverPalette.Scene) -> [Color] {
        let source = tint.rgb.map { CoverPalette.scene(CoverPalette.RGB(red: $0.red, green: $0.green, blue: $0.blue)) }
            ?? scene
        return [Color(source.hero), Color(source.heroRing), Color(source.heroDot)]
    }
}

/// «Волна»: лента уровня последних секунд по низу обложки — старое слева гаснет, новое справа ярче. Между отсчётами
/// лента сдвигается на долю шага (`shift`), поэтому течёт плавно.
private struct LiveCoverWave: View {
    let samples: [Double]
    let shift: Double
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard samples.count > 2 else { return }
            let step = size.width / CGFloat(samples.count - 2)
            let middle = size.height * 0.8
            let depth = size.height * 0.13
            func point(_ index: Int, _ side: CGFloat) -> CGPoint {
                CGPoint(x: (CGFloat(index) - CGFloat(shift)) * step,
                        y: middle - side * (1.5 + depth * CGFloat(samples[index])))
            }
            var ribbon = Path()
            Self.smooth(&ribbon, samples.indices.map { point($0, 1) }, start: true)
            Self.smooth(&ribbon, samples.indices.reversed().map { point($0, -1) }, start: false)
            ribbon.closeSubpath()
            let fade = Gradient(stops: [.init(color: tint.opacity(0), location: 0),
                                        .init(color: tint.opacity(0.7), location: 0.4),
                                        .init(color: tint.opacity(0.95), location: 1)])
            context.fill(ribbon, with: .linearGradient(fade, startPoint: CGPoint(x: 0, y: middle),
                                                       endPoint: CGPoint(x: size.width, y: middle)))
        }
        .shadow(color: .black.opacity(0.25), radius: 3)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Кривая через середины соседних точек (сами точки — опорные): без углов.
    private static func smooth(_ path: inout Path, _ points: [CGPoint], start: Bool) {
        guard let first = points.first, let last = points.last else { return }
        if start { path.move(to: first) } else { path.addLine(to: first) }
        for index in points.indices.dropFirst() {
            let a = points[index - 1], b = points[index]
            path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
        }
        path.addLine(to: last)
    }
}

/// «Спектр»: полосы вокруг обложки — снизу бас, по бокам середина, сверху верх; длина — энергия полосы.
private struct LiveCoverSpectrum: View {
    let spectrum: Spectrum
    let tint: Color
    static let bars = 72
    static let reach: CGFloat = 24
    static let gap: CGFloat = 6

    var body: some View {
        Canvas { context, size in
            let inset = Self.reach + Self.gap
            let side = min(size.width, size.height) - 2 * inset
            guard side > 0 else { return }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            var path = Path()
            for (index, value) in spectrum.ring(Self.bars).enumerated() where value > 0.02 {
                let angle = Double.pi / 2 + 2 * Double.pi * Double(index) / Double(Self.bars)
                let dx = CGFloat(cos(angle)), dy = CGFloat(sin(angle))
                let edge = side / 2 / max(abs(dx), abs(dy))
                let from = edge + Self.gap
                let to = from + max(2, Self.reach * CGFloat(value))
                path.move(to: CGPoint(x: center.x + dx * from, y: center.y + dy * from))
                path.addLine(to: CGPoint(x: center.x + dx * to, y: center.y + dy * to))
            }
            context.stroke(path, with: .color(tint.opacity(0.85)), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
        }
        .padding(-(Self.reach + Self.gap))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// «Аура»: мягкое цветное поле за обложкой. Из обложки — её размытая копия и пятна её цвета; цвет палитры — пятна его
/// оттенков. Яркость и размер — от энергии, пятна плывут по фазе, которая растёт только от звука.
private struct LiveCoverAura<Cover: View>: View {
    let cover: Cover
    let showsCover: Bool
    let colors: [Color]
    let strength: Double
    let phase: Double

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                if showsCover {
                    cover
                        .blur(radius: 44)
                        .scaleEffect(1.15 + 0.25 * strength)
                        .rotationEffect(.degrees(10 * sin(0.5 * phase)))
                        .opacity(0.85 * strength)
                }
                ForEach(colors.indices, id: \.self) { index in
                    let angle = phase + 2 * Double.pi * Double(index) / Double(max(colors.count, 1))
                    Circle()
                        .fill(colors[index])
                        .frame(width: side * (0.7 + 0.25 * strength), height: side * (0.7 + 0.25 * strength))
                        .offset(x: side * 0.3 * cos(angle), y: side * 0.3 * sin(1.3 * angle))
                        .blur(radius: 40)
                        .opacity(0.7 * strength)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .drawingGroup()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// «Винил»: квадрат обложки (уже скруглённый, с тенью — её срезает круг) → круглая пластинка с бороздками, краем
/// «яблока» и отверстием. Выключено — обложка как есть.
private struct VinylShape: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        if isOn {
            content
                .mask(Circle())
                .overlay { VinylGrooves() }
        } else {
            content
        }
    }
}

/// Тень пластинки — снаружи вращения: иначе её смещение вниз ходило бы по кругу вместе с диском.
private struct VinylShadow: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        if isOn {
            content.shadow(color: .black.opacity(0.35), radius: 20, y: 10)
        } else {
            content
        }
    }
}

private struct VinylGrooves: View {
    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                ForEach(0..<7, id: \.self) { ring in
                    Circle()
                        .stroke(.black.opacity(0.16), lineWidth: 0.8)
                        .frame(width: side * (0.95 - 0.08 * Double(ring)))
                }
                Circle()
                    .stroke(.black.opacity(0.3), lineWidth: 1.2)
                    .frame(width: side * 0.34)
                Circle()
                    .fill(.black)
                    .frame(width: side * 0.045)
                    .overlay { Circle().stroke(.white.opacity(0.3), lineWidth: 0.6) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .drawingGroup()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Блик на пластинке: стоит, пока диск крутится под ним.
private struct VinylSheen: View {
    var body: some View {
        Circle()
            .fill(AngularGradient(colors: [.white.opacity(0), .white.opacity(0.16), .white.opacity(0),
                                           .white.opacity(0), .white.opacity(0.16), .white.opacity(0)],
                                  center: .center, angle: .degrees(-30)))
            .blendMode(.screen)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Ореол, круги, полосы «Спектра» и свечение фона под обложкой — в цвет эффекта; форма — квадрат обложки или круг
/// «Винила».
private struct LiveCoverGlow: View {
    let pose: LiveCoverPose
    let tint: Color
    let disc: Bool

    var body: some View {
        let shape = disc ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        ZStack {
            if pose.background > 0.005 {
                Rectangle()
                    .fill(EllipticalGradient(colors: [tint.opacity(0.55), tint.opacity(0)], center: .center,
                                             startRadiusFraction: 0.15, endRadiusFraction: 0.5))
                    .scaleEffect(2.4)
                    .opacity(pose.background)
            }
            if pose.halo > 0.005 {
                shape
                    .fill(tint)
                    .blur(radius: 26)
                    .scaleEffect(1 + 0.08 * pose.halo)
                    .opacity(pose.halo)
            }
            ForEach(Array(pose.ripples.enumerated()), id: \.offset) { _, ripple in
                shape
                    .stroke(tint, lineWidth: 2.5)
                    .scaleEffect(1 + 0.45 * ripple.progress)
                    .opacity((1 - ripple.progress) * 0.85 * ripple.strength)
            }
            if let spectrum = pose.spectrum { LiveCoverSpectrum(spectrum: spectrum, tint: tint) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Живые уровни для «живой обложки» и карточки «Моя волна»: кадры, которые уже прозвучали, и звучащая секунда трека.
/// - Свой движок: кадры измерителя, которые уже прозвучали (host time кадра + задержка вывода ≤ сейчас).
/// - Поток на AVQueuePlayer с tap эквалайзера: кадры ленты эквалайзера по секунде элемента.
/// - Звучащая секунда трека — по `PlaybackClock` (на своём движке — минус задержка вывода).
/// Измерители держит, пока слушает (`listen`): счёт владельцев — каждый слушатель за себя.
@MainActor
final class LiveLevelSource {
    private var meter: LevelMeter?
    private var eqMeters: EQMeterFeed?
    /// Измерители взяты, пока слушаем; nil — отпущены.
    private var hold: MeterHold?
    private var lastIndex: UInt64?
    private var lastEQTime = -1.0
    /// Когда последний раз пришёл кадр своего движка (часы `CACurrentMediaTime`).
    private var engineHeardAt = -10.0
    private var clock = PlaybackClock()
    private var lastElapsed = -1.0
    private var lastPlaying = false
    private var latency = 0.0
    private var latencyCheckedAt = -10.0

    func attach(meter: LevelMeter?, eqMeters: EQMeterFeed) {
        self.meter = meter
        self.eqMeters = eqMeters
        // Уже слушаем — взять новые раньше, чем отпустить старые: без провала.
        if hold != nil { hold = MeterHold(meter: meter, feed: eqMeters) }
    }

    /// Слушать (держать измерители) или перестать. Каждый слушатель держит их за себя: уход одного не глушит другого,
    /// никто не слушает — измерители выключены.
    func listen(_ on: Bool) {
        guard on != (hold != nil) else { return }
        hold = on ? MeterHold(meter: meter, feed: eqMeters) : nil
        if !on {
            lastIndex = nil
            lastEQTime = -1
        }
    }

    /// Кадры, прозвучавшие с прошлого вызова (старые первыми), и звучащая секунда трека. now — `CACurrentMediaTime`.
    func read(at date: Date, now: Double, player: PlayerEngine) -> (levels: [LiveLevels], audible: Double) {
        if now - latencyCheckedAt > 1 {
            // Bluetooth и AirPlay запаздывают на сотни миллисекунд: двигаемся под то, что слышно, а не под то, что посчитано.
            let session = AVAudioSession.sharedInstance()
            latency = session.outputLatency + session.ioBufferDuration
            latencyCheckedAt = now
        }
        let playing = player.isPlaying
        if player.elapsedSeconds != lastElapsed || playing != lastPlaying {
            clock.tick(player.elapsedSeconds, isPlaying: playing, at: date)
            lastElapsed = player.elapsedSeconds
            lastPlaying = playing
        }
        var levels: [LiveLevels] = []
        if let meter {
            // Первое чтение после включения — с текущего места: старые кадры кольца уже отзвучали.
            if lastIndex == nil, meter.count > 0 { lastIndex = meter.count - 1 }
            for frame in meter.frames(after: lastIndex) {
                if frame.hostSeconds > 0, frame.hostSeconds + latency > now { break }    // ещё не прозвучал
                lastIndex = frame.index
                if frame.hostSeconds > 0, now - (frame.hostSeconds + latency) > LiveCoverDriver.freshness { continue }
                levels.append(LiveLevels(time: frame.hostSeconds > 0 ? frame.hostSeconds : now, rmsDB: frame.rmsDB,
                                         bassDB: frame.bassDB, midDB: frame.midDB, trebleDB: frame.trebleDB,
                                         lowDB: frame.lowDB))
            }
            if !levels.isEmpty { engineHeardAt = now }
        }
        let onEngine = now - engineHeardAt < LiveCoverDriver.freshness
        let heard = clock.seconds(at: date)
        if !onEngine, let eqMeters {
            if heard < lastEQTime - 0.5 { lastEQTime = -1 }                                   // перемотка назад
            let frames = eqMeters.recent()
                .filter { $0.itemTime > lastEQTime && $0.itemTime <= heard && heard - $0.itemTime < 0.3 }
                .sorted { $0.itemTime < $1.itemTime }
            for frame in frames {
                levels.append(LiveLevels(time: frame.itemTime, rmsDB: frame.rmsDB, bassDB: frame.bassDB,
                                         midDB: frame.midDB, trebleDB: frame.trebleDB, lowDB: frame.lowDB))
            }
            if let last = frames.last { lastEQTime = last.itemTime }
        }
        // Свой движок считает позицию до вывода: звучит то, что было `latency` назад.
        let ownEngine = meter != nil && player.useLocalEngine && player.currentEntry?.isStream == false
        return (levels, max(0, heard - (onEngine || ownEngine ? latency : 0)))
    }
}

/// Источники сигнала «живой обложки» (`LiveLevelSource`, сетка анализа) → `LiveCoverDriver`. Не наблюдаемый: позу
/// спрашивает `TimelineView` каждый кадр. Движение — от баса живого звука, без него — от баса и долей анализа; «Винил» —
/// по звучащей секунде трека. Ни одного — поза `rest`. Тактильная отдача — на ударах шага, только пока поза считается
/// (обложка на виду, играет).
@MainActor
final class LiveCoverEngine {
    private var driver = LiveCoverDriver(settings: .standard, reduceMotion: false)
    private let source = LiveLevelSource()
    private var lastDate: Date?
    private var lastPose = LiveCoverPose.rest
    private var hasTimeline = false
    private var haptics = HapticGate()
    private var impact: (mode: LiveCoverSettings.Haptics, generator: UIImpactFeedbackGenerator)?

    var signal: LiveSignal { driver.signal }

    /// Поза, пока кадры не идут (пауза, скрыто): «Винил» стоит под последним углом, остальное — покой.
    func restPose(settings: LiveCoverSettings, reduceMotion: Bool) -> LiveCoverPose {
        var pose = LiveCoverPose.rest
        if settings.isOn, settings.style == .vinyl, !reduceMotion, let angle = driver.discAngle { pose.rotation = angle }
        return pose
    }

    func attach(meter: LevelMeter?, eqMeters: EQMeterFeed) {
        source.attach(meter: meter, eqMeters: eqMeters)
    }

    /// Слушать (держать измерители) или перестать — см. `LiveLevelSource.listen`.
    func listen(_ on: Bool) {
        source.listen(on)
    }

    func setTimeline(_ timeline: BeatTimeline?) {
        hasTimeline = timeline != nil
        driver.setTimeline(timeline)
    }

    func pose(at date: Date, player: PlayerEngine, settings: LiveCoverSettings, reduceMotion: Bool) -> LiveCoverPose {
        if date == lastDate { return lastPose }
        lastDate = date
        let now = CACurrentMediaTime()
        driver.settings = settings
        driver.reduceMotion = reduceMotion
        let (levels, audible) = source.read(at: date, now: now, player: player)
        lastPose = driver.step(now: now, playing: player.isPlaying, levels: levels,
                               trackTime: hasTimeline ? audible : nil, playhead: audible)
        feel(settings, now: now)
        return lastPose
    }

    /// Отдача на ударах этого кадра: лёгкий — `.light`, сильный — `.heavy`; сила — по силе доли.
    private func feel(_ settings: LiveCoverSettings, now: Double) {
        guard let strength = haptics.pulse(for: driver.accents, at: now, mode: settings.haptics) else { return }
        if impact?.mode != settings.haptics {
            impact = (settings.haptics, UIImpactFeedbackGenerator(style: settings.haptics == .strong ? .heavy : .light))
        }
        impact?.generator.impactOccurred(intensity: strength)
        impact?.generator.prepare()
    }
}

/// Измерители, взятые одним слушателем: берёт при создании, отпускает ровно один раз — когда его отпустили (nil) или
/// слушатель ушёл из памяти.
final class MeterHold: Sendable {
    private let meter: LevelMeter?
    private let feed: EQMeterFeed?

    init(meter: LevelMeter?, feed: EQMeterFeed?) {
        self.meter = meter
        self.feed = feed
        meter?.acquire()
        feed?.acquire()
    }

    deinit {
        meter?.release()
        feed?.release()
    }
}
