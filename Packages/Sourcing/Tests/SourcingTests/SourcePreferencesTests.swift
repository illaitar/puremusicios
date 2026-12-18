import Testing
import Core
@testable import Sourcing

struct SourcePreferencesTests {
    @Test func manualPriorityNormalizesStoredProvidersAndKeepsDisabledPositions() {
        let automatic = SourcePreferences(disabledRaw: [], jamendoClientID: "")
        #expect(automatic.priorityOrder == nil)
        let unknown = SourcePreferences(disabledRaw: [], jamendoClientID: "", priorityRaw: ["mashup", "new"])
        #expect(unknown.priorityOrder == nil)
        let manual = SourcePreferences(disabledRaw: ["soundcloud"], jamendoClientID: "",
                                       priorityRaw: ["soundcloud", "new", "soundcloud", "archive"])
        let expected: [Provider] = [.soundcloud, .archive, .youtube, .yandex, .jamendo, .zaycev]
        #expect(manual.priorityOrder == expected)
        #expect(!manual.isActive(.soundcloud))
        #expect(manual.setting(.soundcloud, enabled: true).priorityOrder == expected)
    }

    @Test func defaultsEnableAllButJamendoNeedsKey() {
        let p = SourcePreferences()
        #expect(p.isActive(.youtube) && p.isActive(.archive) && p.isActive(.bandcamp))
        #expect(p.isEnabled(.jamendo))
        #expect(!p.isActive(.jamendo))
        #expect(p.isActive(.zaycev))
    }

    @Test func jamendoKeyIsTrimmed() {
        let p = SourcePreferences(jamendoClientID: "  ab12 \n")
        #expect(p.jamendoKey == "ab12")
        #expect(p.isActive(.jamendo))
    }

    @Test func togglingWritesSortedRawValues() {
        let p = SourcePreferences().setting(.youtube, enabled: false).setting(.archive, enabled: false)
        #expect(p.disabledRaw == ["archive", "youtube"])
        #expect(!p.isActive(.youtube))
        #expect(p.setting(.youtube, enabled: true).disabledRaw == ["archive"])
    }

    @Test func unknownStoredNamesAreSkipped() {
        #expect(SourcePreferences(disabledRaw: ["youtube", "spotify"], jamendoClientID: "").disabled == [.youtube])
    }

    /// «Видео YouTube» — свой переключатель в том же `sources.disabled`; без YouTube Music видео нет.
    @Test func videosHaveTheirOwnSwitchUnderYouTube() {
        let p = SourcePreferences()
        #expect(p.showsVideos)
        let off = p.settingVideos(enabled: false)
        #expect(!off.showsVideos && off.isActive(.youtube))
        #expect(off.disabledRaw == ["youtubeVideos"])
        #expect(SourcePreferences(disabledRaw: ["youtubeVideos"], jamendoClientID: "") == off)
        #expect(off.settingVideos(enabled: true).disabledRaw.isEmpty)
        #expect(!p.setting(.youtube, enabled: false).showsVideos)
    }

    @Test func boxHandsOutTheLatestSnapshot() {
        let box = SourcePreferencesBox()
        box.set(SourcePreferences(disabled: [.archive]))
        #expect(!box.current.isActive(.archive))
    }
}
