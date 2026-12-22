import Observation
import Sourcing

extension AppModel {
    /// Настройки «Источников» (и вход/Плюс Яндекса) → снимок для фоновых поиска и сохранения; набор сменился — поиск
    /// переспрашивается.
    func observeSourceSettings() {
        let settings = self.settings
        let yandex = self.yandex
        let box = sources.preferences
        let search = self.search
        let player = self.player
        Task {
            for await preferences in Observations({
                SourcePreferences(settings, yandex: yandex.audioAccess)
            }) {
                let previous = box.current
                guard preferences != previous else { continue }
                box.set(preferences)
                if preferences.priorityOrder != previous.priorityOrder
                    || preferences.isActive(.youtube) != previous.isActive(.youtube)
                    || (preferences.priorityOrder != nil
                        && SourcePreferences.defaultPriority.contains {
                            preferences.isActive($0) != previous.isActive($0)
                        })
                {
                    player.streamRoutingChanged()
                }
                if preferences.disabled != previous.disabled
                    || preferences.videosDisabled != previous.videosDisabled
                    || preferences.jamendoClientID != previous.jamendoClientID
                    || preferences.yandex != previous.yandex
                {
                    Task { await search.submit() }
                }
            }
        }
    }
}
