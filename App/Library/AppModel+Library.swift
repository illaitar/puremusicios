import Core
import Foundation
import Library
import Presentation

extension AppModel {
    /// Треки и альбомы наблюдаются независимо. Успешное чтение снимает ошибку своей подписки.
    func observeLibrary() {
        let store = self.store
        Task { [weak self] in
            await RetryingObservation.run(
                { store.observeTracks() },
                onValue: { self?.prepareLibrarySnapshot($0) },
                onError: { error in
                    self?.libraryState.tracksError = error.map {
                        ErrorText.describe($0, failed: "Библиотека не читается")
                    }
                })
        }
        Task { [weak self] in
            await RetryingObservation.run(
                { store.observeAlbums() },
                onValue: { self?.libraryState.albums = $0 },
                onError: { error in
                    self?.libraryState.albumsError = error.map {
                        ErrorText.describe($0, failed: "Альбомы библиотеки не читаются")
                    }
                })
        }
    }

    private func prepareLibrarySnapshot(_ tracks: [LibraryTrack]) {
        let generation = libraryState.beginSnapshot()
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                AppLibraryState.Snapshot(tracks)
            }.value
            guard let self, libraryState.applyIndexes(snapshot, generation: generation) else {
                return
            }
            applyLibraryChanges(snapshot)
            debugAutoplayIfAsked()
        }
    }

    private func applyLibraryChanges(_ snapshot: AppLibraryState.Snapshot) {
        board.savedKeys = sources.aliases.expand(snapshot.sourceKeys)
        // Изменения обложки и перевод текущего трека в подкасты должны быть видны сразу.
        player.refresh(tracks: snapshot.all)
        player.refreshPlaybackRate()
        if libraryState.updateMusic(snapshot, onChange: { lyrics.libraryChanged($0) }) {
            radioLibraryCache = nil
            transitions.warm(snapshot.music)
        }
        libraryState.updatePodcasts(snapshot.podcasts)
    }
}
