import Core
import Settings
import Sourcing
import SwiftUI

struct SourcePriorityView: View {
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @State private var editMode: EditMode = .inactive

    var body: some View {
        let preferences = SourcePreferences(settings, yandex: app.yandex.audioAccess)
        let order = preferences.priorityOrder ?? SourcePreferences.defaultPriority
        let manual = preferences.priorityOrder != nil
        List {
            Section {
                LabeledContent("Режим", value: manual ? "Вручную" : "Автоматически")
                ForEach(order, id: \.self) { provider in
                    row(provider, preferences: preferences)
                        .accessibilityIdentifier("source-priority-\(provider.rawValue)")
                        .accessibilityActions {
                            if provider != order.first {
                                Button("Выше") { move(provider, by: -1, in: order) }
                            }
                            if provider != order.last {
                                Button("Ниже") { move(provider, by: 1, in: order) }
                            }
                        }
                }
                .onMove { offsets, destination in
                    var updated = order
                    updated.move(fromOffsets: offsets, toOffset: destination)
                    if updated != order { save(updated) }
                }
            } footer: {
                Text(
                    manual
                        ? "При сохранении и прослушивании недоступные площадки пропускаются."
                        : "Переставьте площадки, чтобы задать свой порядок скачивания и прослушивания."
                )
            }
            if manual {
                Section {
                    Button("Вернуть автоматический выбор") {
                        settings.reset(.sourcePriorityOrder)
                        editMode = .inactive
                    }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle("Приоритет площадок")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(editMode.isEditing ? "Готово" : "Изменить") {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }
            }
        }
    }

    private func row(_ provider: Provider, preferences: SourcePreferences) -> some View {
        LabeledContent {
            if !preferences.isEnabled(provider) {
                Text("Выключена")
            } else if !preferences.isActive(provider) {
                Text("Недоступна")
            }
        } label: {
            Text(provider.displayName)
        }
    }

    private func move(_ provider: Provider, by offset: Int, in order: [Provider]) {
        guard let index = order.firstIndex(of: provider), order.indices.contains(index + offset)
        else { return }
        var updated = order
        updated.swapAt(index, index + offset)
        save(updated)
    }

    private func save(_ order: [Provider]) {
        settings[.sourcePriorityOrder] = order.map(\.rawValue)
    }
}
