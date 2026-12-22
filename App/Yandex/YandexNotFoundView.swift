import SwiftUI
import Core
import Sourcing

/// «Не найдено»: нажатие открывает трек в «Поиске» (тот же запрос, что у импорта); «Искать снова» — новый поиск
/// для всех ненайденных.
struct YandexNotFoundView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            Section {
                ForEach(app.yandex.notFound) { row in
                    Button { find(row.track) } label: { YandexTrackHeader(track: row.track) }
                        .foregroundStyle(.primary)
                }
            } footer: {
                Text("Нажми на трек — он откроется в «Поиске». Нашёл — поставь ♥ или добавь в плейлист сам.")
            }
            Section {
                Button("Искать снова") { Task { await app.yandex.searchAgain() } }
                    .disabled(app.yandex.phase.isBusy || app.yandex.notFound.isEmpty)
                YandexPhaseRow(phase: app.yandex.phase)
            }
        }
        .navigationTitle("Не найдено")
    }

    private func find(_ track: YandexTrack) {
        app.search.query = YandexMatcher.query(track)
        app.navigation.tab = .search
    }
}
