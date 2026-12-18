import Equalizer
import SwiftUI

/// Навигация A: «Главная · Поиск · Моё» (§3.3 спеки) и «Настройки», мини-плеер над вкладками.
struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var navigation = app.navigation
        let eq = app.eq
        TabView(selection: $navigation.tab) {
            Tab(value: AppTab.home) {
                HomeView()
            } label: {
                TabIcon("Главная", systemImage: "house")
            }
            Tab(value: AppTab.search) {
                SearchView()
            } label: {
                TabIcon("Поиск", systemImage: "magnifyingglass")
            }
            Tab(value: AppTab.mine) {
                MineView()
            } label: {
                TabIcon("Моё", systemImage: "music.note.list")
            }
            Tab(value: AppTab.settings) {
                SettingsView()
            } label: {
                TabIcon("Настройки", systemImage: "gearshape")
            }
        }
        .tabViewBottomAccessory {
            MiniPlayerView { app.navigation.showsNowPlaying = true }
        }
        .sheet(isPresented: $navigation.showsNowPlaying) {
            NowPlayingView()
        }
        // Экран EQ из тоста («Настроить»), когда «Сейчас играет» закрыт; при открытом — его покажет NowPlayingView.
        .sheet(
            isPresented: Binding(
                get: { eq.showsScreen && !app.navigation.showsNowPlaying },
                set: { eq.showsScreen = $0 })
        ) {
            NavigationStack { EQScreen() }
        }
        .overlay(alignment: .top) {
            // Тост очереди — под тостом эквалайзера, не поверх.
            VStack(spacing: 0) {
                EQToastView()
                NoticeToastView()
                ListsErrorToast()
            }
        }
        .environment(eq)
        .recognitionSheet()
        .shazamSheet()
        // «Открыть в Пластинке» из «Файлов» и других приложений.
        .onOpenURL { url in
            guard url.isFileURL else { return }
            app.navigation.tab = .mine
            app.importFiles([url])
        }
        // Итог импорта одной строкой.
        .alert(
            app.importer.summary ?? "",
            isPresented: Binding(
                get: { app.importer.summary != nil },
                set: { if !$0 { app.importer.clearSummary() } })
        ) {
            Button("OK", role: .cancel) {}
        }
    }
}

/// Значок вкладки без подписи (как в образце): название остаётся для VoiceOver.
private struct TabIcon: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.iconOnly)
    }
}
