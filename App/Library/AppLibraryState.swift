import Core
import Library
import Observation
import Presentation

@MainActor @Observable
final class AppLibraryState {
    struct Snapshot: Sendable {
        let all: [LibraryTrack]
        let music: [LibraryTrack]
        let podcasts: [LibraryTrack]
        let artists: [LibraryArtist]
        let sourceKeys: Set<String>
        let tracksBySourceKey: [String: LibraryTrack]
        let musicIndexByID: [String: Int]

        nonisolated init(_ tracks: [LibraryTrack]) {
            let split = PodcastShelf.split(tracks)
            all = tracks
            music = split.music
            podcasts = split.podcasts
            artists = LibrarySearch.artists(in: split.music)

            var keys = Set<String>()
            var bySourceKey: [String: LibraryTrack] = [:]
            keys.reserveCapacity(tracks.count)
            bySourceKey.reserveCapacity(tracks.count)
            for track in tracks {
                let key = track.sourceKey
                if keys.insert(key).inserted { bySourceKey[key] = track }
            }
            sourceKeys = keys
            tracksBySourceKey = bySourceKey

            var musicIndex: [String: Int] = [:]
            musicIndex.reserveCapacity(split.music.count)
            for (index, track) in split.music.enumerated() where musicIndex[track.id] == nil {
                musicIndex[track.id] = index
            }
            musicIndexByID = musicIndex
        }
    }

    private(set) var allTracks: [LibraryTrack] = []
    private(set) var music: [LibraryTrack] = []
    private(set) var podcasts: [LibraryTrack] = []
    private(set) var artists: [LibraryArtist] = []
    var albums: [LibraryAlbum] = []
    var tracksError: String?
    var albumsError: String?
    var error: String? { tracksError ?? albumsError }

    @ObservationIgnored private(set) var tracksBySourceKey: [String: LibraryTrack] = [:]
    @ObservationIgnored private(set) var musicIndexByID: [String: Int] = [:]
    @ObservationIgnored private var generation = 0

    func beginSnapshot() -> Int {
        generation += 1
        return generation
    }

    func applyIndexes(_ snapshot: Snapshot, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        allTracks = snapshot.all
        tracksBySourceKey = snapshot.tracksBySourceKey
        musicIndexByID = snapshot.musicIndexByID
        return true
    }

    func updateMusic(_ snapshot: Snapshot, onChange: ([LibraryTrack]) -> Void) -> Bool {
        guard snapshot.music != music else { return false }
        music = snapshot.music
        onChange(snapshot.music)
        artists = snapshot.artists
        return true
    }

    func updatePodcasts(_ tracks: [LibraryTrack]) {
        if tracks != podcasts { podcasts = tracks }
    }
}
