import SwiftUI
import Presentation

/// «Моя волна» на Главной (план 18, редизайн A): карточка 310 pt со скруглением 26 — живой фон `WaveField`
/// (расплавленное золото на чёрном; покой — медленный дрейф, играет волна — быстрее и от звука). «Слушать» —
/// бесконечное радио по лайкам и журналу; «Настроить» — режим. Низ карточки тёмный, под текстом ещё затемнение.
struct WaveCard: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var tuning = false
    @State private var shown = false
    @State private var inScroll = true

    var body: some View {
        let mode = app.waveMode
        ZStack(alignment: .bottomLeading) {
            WaveField(live: isLive, visible: isVisible)
            LinearGradient(stops: [.init(color: .clear, location: 0.42),
                                   .init(color: .black.opacity(0.5), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 0) {
                Text(caption(mode))
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.72))
                Text("Моя волна")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
                HStack(spacing: 8) {
                    listenButton
                    Button {
                        tuning = true
                    } label: {
                        Text("Настроить")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .background(.white.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Режим волны")
                }
            }
            .padding(22)
        }
        .frame(height: 310)
        .background(WaveMesh.ink)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(.white.opacity(0.07), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .onAppear { shown = true }
        .onDisappear { shown = false }
        .onScrollVisibilityChange(threshold: 0.02) { inScroll = $0 }
        .sheet(isPresented: $tuning) { WaveTuningSheet() }
        #if DEBUG
        .task { await demoScript() }
        #endif
    }

    /// Волна играет — фону больше энергии.
    private var isLive: Bool {
        app.player.isPlaying && (app.isWaveOn || Self.demoLive)
    }

    #if DEBUG
    /// Демо для Симулятора (DemoLibrary): волну без сети не включить — `-NDemoWave live` рисует её по любому треку;
    /// `-NDemoWave script` (с `-NDemoPlay 0 -NDemoPause YES`) — ещё и сам ставит трек: 4 с покоя, 6 с игры, пауза.
    private static var demoLive: Bool { UserDefaults.standard.string(forKey: "NDemoWave") != nil }

    private func demoScript() async {
        guard UserDefaults.standard.string(forKey: "NDemoWave") == "script" else { return }
        for _ in 0..<100 where app.player.currentEntry == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .seconds(4))
        if !app.player.isPlaying { app.player.togglePlayPause() }
        try? await Task.sleep(for: .seconds(6))
        app.player.pause()
    }
    #else
    private static let demoLive = false
    #endif

    /// Фон рисуется, только пока карточку видно: Главная, в прокрутке, без «Сейчас играет» и листов поверх.
    private var isVisible: Bool {
        shown && inScroll && scenePhase == .active && app.navigation.tab == .home && !app.navigation.showsNowPlaying && !tuning
            && !app.eq.showsScreen
    }

    /// Под заголовком: что за волна; затравки нет — почему кнопка неактивна.
    private func caption(_ mode: Wave.Mode) -> String {
        guard app.canStartWave || app.isWaveOn else { return "Поставь ♥ или послушай что-нибудь — волна начнётся с этого" }
        return mode.subtitle
    }

    /// «Слушать» — включить; волна уже играет — пауза и продолжение; собирается — спиннер. Жёлтая, как акцент.
    @ViewBuilder private var listenButton: some View {
        let player = app.player
        let on = app.isWaveOn
        let loading = app.isWaveLoading
        let (title, icon): (String, String) = loading ? ("Подбираю…", "")
            : on ? (player.isPlaying ? ("Пауза", "pause.fill") : ("Продолжить", "play.fill"))
            : ("Слушать", "play.fill")
        Button {
            if on {
                player.togglePlayPause()
            } else {
                app.startWave()
            }
        } label: {
            HStack(spacing: 8) {
                if loading {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: icon).font(.subheadline)
                }
                Text(title).font(.body.weight(.semibold))
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 20)
            .frame(height: 44)
            .background(Color.accentColor, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(loading || (!on && !app.canStartWave))
        .opacity(!on && !app.canStartWave ? 0.6 : 1)
        .accessibilityLabel(on ? title : "Слушать «Мою волну»")
    }
}

/// «Настроить»: только режимы, за которыми есть данные. Играет волна — смена режима включает её заново.
struct WaveTuningSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Wave.Mode.allCases) { mode in
                        Button {
                            let changed = mode != app.waveMode
                            app.waveMode = mode
                            if changed, app.isWaveOn { app.startWave() }
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mode.title).foregroundStyle(Color.primary)
                                    Text(mode.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if mode == app.waveMode {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(mode == app.waveMode ? .isSelected : [])
                    }
                } footer: {
                    Text(app.isWaveOn ? "Волна играет — новый режим включится сразу." : "Режим запоминается.")
                }
            }
            .navigationTitle("Моя волна")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
