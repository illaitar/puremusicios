import Core
import Foundation
import Settings
import Sourcing
import Testing

@testable import Plastinka

@MainActor
struct SourcePrioritySettingsTests {
    @Test func closedAndReopenedSettingsKeepPriorityAndResetIndependentlyOfAvailability() throws {
        let name = "source-priority-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        let order: [Provider] = [.soundcloud, .youtube, .yandex, .archive, .jamendo]
        settings[.sourcePriorityOrder] = order.map(\.rawValue)
        settings[.disabledSources] = [Provider.soundcloud.rawValue]

        let reopened = SettingsStore(defaults: try #require(UserDefaults(suiteName: name)))
        #expect(SourcePreferences(reopened, yandex: .ready).priorityOrder == order + [.zaycev])
        #expect(!SourcePreferences(reopened, yandex: .ready).isActive(.soundcloud))
        reopened[.disabledSources] = []
        #expect(SourcePreferences(reopened, yandex: .ready).priorityOrder?.first == .soundcloud)
        #expect(SourcePreferences(reopened, yandex: .ready).isActive(.soundcloud))
        reopened.reset(.sourcePriorityOrder)
        #expect(SourcePreferences(reopened, yandex: .ready).priorityOrder == nil)
    }
}
