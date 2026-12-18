import SwiftUI

/// «Настройки»: список секций. Секция — свой файл `App/Settings/<Name>Section.swift` (View, отдающий `Section`)
/// и одна строка ниже. Настройки секции читает и пишет `@Environment(SettingsStore.self)`; свои ключи она объявляет
/// у себя (`extension SettingsKey where Value == …`).
struct SettingsView: View {
    @State private var showsZaycevAccount = false

    var body: some View {
        NavigationStack {
            List {
                // Секции по порядку. Новые — выше «О приложении».
                EqualizerSection()
                PlaybackSection()
                PlayerSection()
                QualitySection()
                PodcastsSection()
                BackupsSection()
                SourcesSection { showsZaycevAccount = true }
                CoversSection()
                ExperimentsSection()
                YandexSection()
                ReleasesSection()
                AboutSection()
            }
            .navigationTitle("Настройки")
            .sheet(isPresented: $showsZaycevAccount) { ZaycevAccountSheet() }
        }
    }
}
