import Core
import Presentation
import Settings
import Sourcing
import SwiftUI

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

/// «Источники»: приоритет, переключатели площадок, «Видео YouTube» и ключ Jamendo.
struct SourcesSection: View {
    let openZaycevAccount: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @State private var keyDraft = ""
    @State private var keyCheck: String?
    @State private var checking = false

    var body: some View {
        Section {
            NavigationLink {
                SourcePriorityView()
            } label: {
                LabeledContent(
                    "Приоритет площадок",
                    value: preferences.priorityOrder == nil ? "Авто" : "Вручную")
            }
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
            Button("Аккаунт Zaycev.net", action: openZaycevAccount)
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
            Text(
                """
                Поиск идёт по всем доступным площадкам одним списком. Видео YouTube идут отдельной группой. \
                Ключ Jamendo можно получить на devportal.jamendo.com.
                """
            )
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
                ?? "полные версии треков, AAC 160"
        }
        if provider == .zaycev {
            return app.sources.status.note(for: .zaycev)
                ?? "прослушивание и доступные загрузки без входа"
        }
        if !preferences.isActive(provider) { return "нужен client_id — ниже" }
        return app.sources.status.note(for: provider)
    }

    /// Вход и подписка определяют, доступны ли полные треки Яндекса.
    private var yandexCaption: String {
        switch app.yandex.audioAccess {
        case .signedOut:
            return "войди в Яндекс: «Переезд» → «Яндекс Музыка» ниже"
        case .noPlus:
            return "Нужна подписка Плюс — без неё Яндекс отдаёт только отрывки"
        case .ready:
            if let note = app.sources.status.note(for: .yandex) { return note }
            return app.yandex.hasPlus == true ? "Плюс активен, MP3 320" : "Полные треки, MP3 320"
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
