import SwiftUI
import UIKit
import Presentation

extension View {
    /// Лист «Распознать» над корнем: «Слушаю…», карточка песни, причина неудачи, «Распознанное». Команда «Распознать
    /// песню» (Siri, «Быстрые команды») открывает его сразу на «Слушаю…».
    func shazamSheet() -> some View {
        modifier(ShazamSheetHost())
    }
}

private struct ShazamSheetHost: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    private let launch = ShazamLaunch.shared

    func body(content: Content) -> some View {
        let shazam = app.shazam
        content
            .sheet(isPresented: Binding(
                get: { (shazam.phase != .idle || shazam.showsHistory) && !app.navigation.showsNowPlaying },
                set: { shown in
                    guard !shown else { return }
                    shazam.dismiss()                    // смахнули «Слушаю…» — то же, что «Отмена»
                    shazam.showsHistory = false
                })) {
                ShazamSheet()
            }
            .onChange(of: launch.pending, initial: true) { take() }
            .onChange(of: scenePhase) { take() }
    }

    /// Команда снаружи: «Сейчас играет» и экран эквалайзера закрываются, «Распознать» — когда они ушли.
    private func take() {
        guard launch.pending, scenePhase == .active else { return }
        launch.pending = false
        let covered = app.navigation.showsNowPlaying || app.eq.showsScreen
        app.navigation.showsNowPlaying = false
        app.eq.showsScreen = false
        let shazam = app.shazam
        guard covered else {
            shazam.start()
            return
        }
        // Два листа в одном кадре SwiftUI не меняет: новый — после того, как старый уехал.
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            shazam.start()
        }
    }
}

/// Содержимое листа по ходу «Распознать»; без него — «Распознанное».
struct ShazamSheet: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let shazam = app.shazam
        NavigationStack {
            switch shazam.phase {
            case .listening:
                ShazamListeningView()
            case .failed(let reason):
                ShazamFailedView(reason: reason)
            case .result(let result):
                ShazamResultCard(result: result)
            case .idle:
                RecognizedHistoryView()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: shazam.phase)
    }
}

/// «Слушаю…»: кольца дышат уровнем микрофона, полоска — набранные секунды, «Отмена» — в любой момент.
struct ShazamListeningView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shazam = app.shazam
        let total = shazam.schedule.maxSeconds
        VStack(spacing: 28) {
            Spacer()
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                LevelRings(level: reduceMotion ? 0 : Double(shazam.level),
                           time: reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate)
            }
            .frame(width: 220, height: 220)
            .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text("Слушаю…")
                    .font(.title2.weight(.semibold))
                Text(Self.caption(attempt: shazam.attempt))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
            }
            ProgressView(value: min(shazam.heardSeconds, total), total: max(total, 1))
                .frame(maxWidth: 220)
                .accessibilityLabel("Записано")
                .accessibilityValue("\(Int(shazam.heardSeconds)) из \(Int(total)) секунд")
            Spacer()
            Button("Отмена", role: .cancel) { shazam.cancel() }
                .buttonStyle(.glass)
                .controlSize(.large)
        }
        .padding()
        .frame(maxWidth: .infinity)
        .navigationTitle("Распознать")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func caption(attempt: Int) -> String {
        switch attempt {
        case 0: "Поднеси телефон поближе к звуку"
        case 1: "Сверяю отпечаток…"
        default: "Пока не узнал — слушаю дальше"
        }
    }
}

/// Кольца вокруг значка: громче звук — шире кольца; тихо — едва дышат.
private struct LevelRings: View {
    let level: Double
    let time: Double

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { ring in
                let breath = (sin(time * 1.6 - Double(ring) * 0.9) + 1) / 2
                let scale = 0.55 + Double(ring + 1) * 0.15 * (0.35 + 0.65 * level) + breath * 0.03
                Circle()
                    .fill(Color.accentColor.opacity(0.10 + 0.08 * Double(2 - ring)))
                    .scaleEffect(scale)
            }
            Circle()
                .fill(Color.accentColor)
                .frame(width: 104, height: 104)
                .scaleEffect(1 + level * 0.08)
            Image(systemName: "waveform")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.black)
        }
    }
}

/// Не узнал, нет сети, сервис молчит, нет микрофона: причина и «Ещё раз»; без разрешения — «Открыть Настройки».
struct ShazamFailedView: View {
    let reason: String
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL

    var body: some View {
        let shazam = app.shazam
        ContentUnavailableView {
            Label(reason, systemImage: shazam.micDenied ? "mic.slash" : "waveform.badge.exclamationmark")
        } actions: {
            Button("Ещё раз") { shazam.start() }
                .buttonStyle(.glassProminent)
                .foregroundStyle(.black)
                .controlSize(.large)
            if shazam.micDenied, let settings = URL(string: UIApplication.openSettingsURLString) {
                Button("Открыть Настройки") { openURL(settings) }
            }
        }
        .navigationTitle("Распознать")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if shazam.showsHistory {
                    Button("Распознанное", systemImage: "chevron.backward") { shazam.dismiss() }
                } else {
                    Button("Закрыть", role: .close) { shazam.dismiss() }
                }
            }
        }
    }
}
