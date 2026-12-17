import SwiftUI
import Library
import Presentation
import Settings
import Sourcing

/// «Настройки» → «Яндекс Музыка» (план 09): вход, импорт и «Подтянуть новое», итог сопоставления, загрузки.
struct YandexScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @State private var showsLogin = false

    var body: some View {
        let yandex = app.yandex
        List {
            Section {
                if yandex.isSignedIn {
                    LabeledContent("Аккаунт", value: yandex.login ?? "вход выполнен")
                    if let plus = yandex.hasPlus {
                        LabeledContent("Плюс", value: plus ? "есть — треки качаются с Яндекса" : "нет — только YouTube")
                    }
                    Button("Выйти", role: .destructive) { yandex.signOut() }
                } else {
                    Button("Войти в Яндекс") { showsLogin = true }
                }
            } footer: {
                Text("Вход — на странице Яндекса: пароль приложение не видит. Токен хранится только в связке ключей этого телефона.")
            }
            Section {
                Button(yandex.summary.hasImported ? "Подтянуть новое из Яндекса" : "Импортировать библиотеку") {
                    Task { await yandex.run() }
                }
                .disabled(!yandex.isSignedIn || yandex.phase.isBusy)
                YandexPhaseRow(phase: yandex.phase)
                if let error = yandex.actionError {
                    Text(error).foregroundStyle(.red)
                }
            } footer: {
                Text(importFooter)
            }
            if yandex.summary.hasImported {
                YandexResultSection()
            }
            DownloadJobsSection()
        }
        .navigationTitle("Яндекс Музыка")
        .task {
            await yandex.reload()
            await app.downloadJobs.refresh()
            await yandex.checkAccount()
        }
        .sheet(isPresented: $showsLogin) {
            YandexLoginSheet { token in Task { await yandex.signIn(token: token) } }
        }
    }
}

extension YandexScreen {
    /// План 29: Яндекс отдаёт звук — треки качаются прямо с него, без поиска в YouTube.
    private var importFooter: String {
        let common = "Лайки с датами, плейлисты, лайкнутые альбомы и исполнители; найденное сразу появляется в «Моё» и докачивается. Повторный импорт добавляет только новое, сохранённое не перекачивается."
        let audio = SourcePreferences(settings, yandex: app.yandex.audioAccess).isActive(.yandex)
        return audio
            ? common + " Треки качаются прямо с Яндекса (MP3 320 → наш формат), по одному; YouTube — запасной."
            : common + " Каждый трек ищется в «Песнях» YouTube Music."
    }
}

/// Шаг импорта: что забирается, ход сопоставления, итог или причина.
struct YandexPhaseRow: View {
    let phase: YandexImport.Phase

    var body: some View {
        switch phase {
        case .idle:
            EmptyView()
        case .working(let step):
            HStack(spacing: 12) {
                ProgressView()
                Text(step)
            }
        case .matching(let done, let total):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                Text("Ищу в YouTube Music: \(done) из \(total)").font(.caption).foregroundStyle(.secondary)
            }
        case .finished(let text):
            Text(text)
        case .failed(let text):
            Text(text).foregroundStyle(.red)
        }
    }
}

/// Итог: сколько чего пришло и как сопоставилось.
struct YandexResultSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let summary = app.yandex.summary
        Section("Из Яндекса") {
            LabeledContent("Треков", value: "\(summary.tracks)")
            LabeledContent("В «Мне нравится»", value: "\(summary.liked)")
            LabeledContent("Плейлистов", value: "\(summary.playlists)")
            LabeledContent("Нашлись", value: "\(summary.auto + summary.picked)")
            NavigationLink { YandexReviewView() } label: { LabeledContent("Проверь", value: "\(summary.review)") }
            NavigationLink { YandexNotFoundView() } label: { LabeledContent("Не найдено", value: "\(summary.notFound)") }
            if summary.waiting > 0 {
                LabeledContent("Ещё не искали", value: "\(summary.waiting)")
            }
            NavigationLink { YandexMarksView(kind: .album) } label: { LabeledContent("Альбомы", value: "\(summary.albums)") }
            NavigationLink { YandexMarksView(kind: .artist) } label: {
                LabeledContent("Исполнители", value: "\(summary.artists)")
            }
            LabeledContent("Дизлайков сохранено", value: "\(summary.dislikes)")
        }
    }
}

/// Постоянная очередь загрузок: счёт, пауза, повторы.
struct DownloadJobsSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let jobs = app.downloadJobs
        let background = app.backgroundDownloads
        let counts = jobs.counts
        if counts.total > 0 {
            Section {
                LabeledContent("Скачано", value: "\(counts.done) из \(counts.total)")
                if counts.left > 0 { LabeledContent("В очереди", value: "\(counts.left)") }
                if counts.failed > 0 { LabeledContent("Не скачались", value: "\(counts.failed)") }
                if background.inBackground > 0 {
                    LabeledContent("Докачается в фоне", value: "\(background.inBackground)")
                }
                if background.failedCount > 0 {
                    LabeledContent("Не докачались в фоне", value: "\(background.failedCount)")
                }
                if let reason = background.lastFailure {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                if let next = jobs.nextRetry {
                    LabeledContent("Повтор после сбоя", value: next.formatted(date: .omitted, time: .standard))
                }
                if jobs.paused {
                    Text("Загрузки на паузе до нажатия «Продолжить», даже после перезапуска.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Продолжить") { Task { await jobs.resume() } }
                } else if counts.left > 0 {
                    Button("Остановить загрузки") {
                        jobs.stopAll()
                        background.stopAll()
                    }
                }
                if counts.failed > 0 {
                    Button("Повторить несохранённые") { Task { await jobs.retryFailed() } }
                }
                if let error = jobs.error {
                    Text(error).foregroundStyle(.red)
                }
            } header: {
                Text("Загрузки")
            } footer: {
                Text("По три сразу, свежие лайки первыми. Сбой сети — повтор через 30 с и через 2 мин. Свернул приложение — начатые и ближайшие треки докачивает система (взятые уже в фоне она может отложить до Wi‑Fi и зарядки), упаковка — когда приложение снова получит время.")
            }
        }
    }
}
