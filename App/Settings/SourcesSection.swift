import SwiftUI
import Core
import Presentation
import Settings
import Sourcing

extension SettingsKey where Value == [String] {
    /// Выключенные источники (`Provider.rawValue`) и «Видео YouTube» (`youtubeVideos`); по умолчанию включено всё.
    static var disabledSources: Self { .init("sources.disabled", default: []) }
    static var sourcePriorityOrder: Self { .init("sources.priorityOrder", default: []) }
}

extension SettingsKey where Value == String {
    /// client_id Jamendo, который пользователь получил сам (devportal.jamendo.com). Пустой — Jamendo не участвует.
    static var jamendoClientID: Self { .init("sources.jamendoClientID", default: "") }
}

extension SourcePreferences {
    /// Снимок настроек «Источников»; yandex — вход и Плюс (`YandexImport.audioAccess`): это не настройка, но без них
    /// Яндекс не участвует.
    @MainActor init(_ settings: SettingsStore, yandex: YandexAccess) {
        self.init(
            disabledRaw: settings[.disabledSources], jamendoClientID: settings[.jamendoClientID],
            yandex: yandex, priorityRaw: settings[.sourcePriorityOrder])
    }
}

/// «Источники»: переключатель у каждого источника (YouTube тоже), «Видео YouTube» и ключ Jamendo. Откуда брать трек, приложение
/// решает само: лучший файл из включённых (решение пользователя 2026-12-06).
struct SourcesSection: View {
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @State private var keyDraft = ""
    @State private var keyCheck: String?
    @State private var checking = false

    var body: some View {
        Section {
            ForEach(app.sources.providers, id: \.self) { provider in
                Toggle(isOn: enabled(provider)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(provider.displayName)
                        if let caption = caption(provider) {
                            Text(caption).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Toggle(isOn: videosEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Видео YouTube")
                    Text(videosCaption).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!preferences.isEnabled(.youtube))
            TextField("client_id Jamendo", text: $keyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.body.monospaced())
            Button(checking ? "Проверяю…" : "Сохранить и проверить ключ") {
                Task { await saveKey() }
            }
            .disabled(checking)
            if let keyCheck {
                Text(keyCheck).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Источники")
        } footer: {
            Text("Поиск идёт по всем включённым источникам одним списком, видео YouTube — группой под ним. Сохраняется лучший файл: без потерь, затем Яндекс Музыка (со входом и Плюсом), YouTube, SoundCloud (AAC 160, без отрывков Go+), затем остальные по качеству — MP3 320, MP3 128; не вышло — следующий источник. Слушать — сначала YouTube. Ключ Jamendo получи сам на devportal.jamendo.com.")
        }
        .onAppear { keyDraft = settings[.jamendoClientID] }
        .task { await app.yandex.checkAccount() }
    }

    /// Снимок «Источников» с входом и Плюсом Яндекса.
    private var preferences: SourcePreferences {
        SourcePreferences(settings, yandex: app.yandex.audioAccess)
    }

    private func enabled(_ provider: Provider) -> Binding<Bool> {
        Binding {
            preferences.isEnabled(provider)
        } set: { on in
            settings[.disabledSources] = preferences.setting(provider, enabled: on).disabledRaw
        }
    }

    /// «Видео YouTube»: своя группа под песнями; хранится строкой `youtubeVideos` в том же `sources.disabled`.
    private var videosEnabled: Binding<Bool> {
        Binding {
            !preferences.videosDisabled
        } set: { on in
            settings[.disabledSources] = preferences.settingVideos(enabled: on).disabledRaw
        }
    }

    private var videosCaption: String {
        preferences.isEnabled(.youtube)
            ? "концерты, каверы и редкие записи — группой под песнями"
            : "работает только с включённым YouTube Music"
    }

    /// Подпись под источником: чего ему не хватает или как он ответил при последнем поиске.
    private func caption(_ provider: Provider) -> String? {
        let preferences = self.preferences
        if provider == .bandcamp { return "только по ссылке на трек или альбом" }
        guard preferences.isEnabled(provider) else { return nil }
        if provider == .yandex { return yandexCaption }
        if provider == .soundcloud {
            return app.sources.status.note(for: .soundcloud)
                ?? "запасной после Яндекса и YouTube: AAC 160 → наш формат; отрывки Go+ не сохраняю"
        }
        if !preferences.isActive(provider) { return "нужен client_id — ниже" }
        return app.sources.status.note(for: provider)
    }

    /// План 29, решение 12: порядок источников не настраивается — подпись говорит, что Яндекс делает сейчас.
    private var yandexCaption: String {
        switch app.yandex.audioAccess {
        case .signedOut:
            return "войди в Яндекс: «Переезд» → «Яндекс Музыка» ниже"
        case .noPlus:
            return "Нужна подписка Плюс — без неё Яндекс отдаёт только отрывки"
        case .ready:
            if let note = app.sources.status.note(for: .yandex) { return note }
            let first = "сохраняю отсюда первым (MP3 320 → наш формат), YouTube — запасной"
            return app.yandex.hasPlus == true ? "Плюс есть: " + first : first
        }
    }

    private func saveKey() async {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        settings[.jamendoClientID] = key
        guard !key.isEmpty else {
            keyCheck = "Ключ убран — Jamendo не участвует в поиске"
            return
        }
        checking = true
        defer { checking = false }
        switch await JamendoSource.check(clientID: key) {
        case .works: keyCheck = "Ключ работает"
        case .rejected: keyCheck = "Jamendo не принял ключ — проверь его на devportal.jamendo.com"
        case .failed(let error): keyCheck = ErrorText.describe(error, failed: "Ключ не проверен")
        }
    }
}
