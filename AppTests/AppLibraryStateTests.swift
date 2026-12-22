import Library
import Testing

@testable import Plastinka

@MainActor
struct AppLibraryStateTests {
    @Test func aLateSnapshotCannotReplaceTheCurrentIndexes() {
        let library = AppLibraryState()
        let older = library.beginSnapshot()
        let newer = library.beginSnapshot()

        let fresh = track(id: "fresh")
        let stale = track(id: "stale")
        #expect(library.applyIndexes(.init([fresh]), generation: newer))
        #expect(!library.applyIndexes(.init([stale]), generation: older))

        #expect(library.allTracks == [fresh])
        #expect(library.tracksBySourceKey[fresh.sourceKey] == fresh)
        #expect(library.tracksBySourceKey[stale.sourceKey] == nil)
        #expect(library.musicIndexByID == ["fresh": 0])
    }

    private func track(id: String) -> LibraryTrack {
        LibraryTrack(
            id: id, title: id, artistName: nil, albumTitle: nil, durationMs: 10_000, gainDB: 0,
            createdAt: "2026-01-01", provider: .fileImport, providerID: id,
            fileRelativePath: "\(id).caf", codec: .opus, kbps: 96, sizeBytes: 1024,
            coverSHA256: nil, coverTintHex: nil)
    }
}
