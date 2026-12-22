import Foundation
import Core
import Library
import Presentation
import Recognizer
import Sourcing

/// План 04: распознавание сохранённых видео и обложки. Каталоги — iTunes, MusicBrainz, Deezer (без ключей, без cookie,
/// User-Agent общий); библиотека и CoverStore — вне главного потока.
extension AppModel {
    /// Зависимости доски распознаваний. Закрытия @Sendable не наследуют главный актор: база и диск — в фоне.
    nonisolated static func recognitionDependencies(store: LibraryStore, covers: CoverStore,
                                                    lookup: MetadataLookup = MetadataLookup()) -> RecognitionBoard.Dependencies {
        RecognitionBoard.Dependencies(
            lookup: { title, artist, seconds in await lookup.candidates(title: title, artist: artist, seconds: seconds) },
            download: { url in try await lookup.image(url) },
            ingest: { data, source in try covers.ingest(data, source: source) },
            apply: { id, edit, cover in try store.applyMetadata(trackID: id, edit, cover: cover) },
            setCover: { cover, scope in try store.setCover(cover, scope: scope) },
            needsReview: { id in try store.markNeedsReview(id) },
            reviewed: { id in try store.markReviewed(id) },
            pendingReview: { try store.tracksNeedingReview() },
            videoFrames: { try store.tracksWithVideoFrameCovers() },
            // «Готово» в шторке — выбор пользователя: правка руками снимается, на экранах — выбранное.
            choose: { id, edit, cover in try store.applyMetadata(trackID: id, edit, cover: cover, replacingEdit: true) })
    }

    /// Зависимости шторки «Обложка»: варианты из каталогов, картинка без cookie, CoverStore и библиотека — в фоне.
    nonisolated static func coverPickerDependencies(store: LibraryStore, covers: CoverStore,
                                                    lookup: MetadataLookup = MetadataLookup()) -> CoverPickerModel.Dependencies {
        CoverPickerModel.Dependencies(
            options: { artist, album, title in await lookup.coverOptions(artist: artist, album: album, title: title) },
            download: { url in try await lookup.image(url) },
            ingest: { data, source in try covers.ingest(data, source: source) },
            setCover: { cover, scope in try store.setCover(cover, scope: scope) })
    }

    func coverPickerDependencies() -> CoverPickerModel.Dependencies {
        Self.coverPickerDependencies(store: store, covers: CoverStore(paths: paths))
    }

    /// Сохранённое видео (YouTube без альбома — строка «Видео» или ссылка) распознаётся после `commitVersion`.
    /// Песни YouTube Music уже чистые и с альбомом — их не трогаем. Тост — для того, что случилось без шторки.
    func connectRecognition() {
        let recognition = self.recognition
        let board = self.board
        let store = self.store
        board.onSaved = { [weak board] candidate, trackID in
            // Перекачка из копии/Яндекса: метаданные уже восстановлены — ни шторки, ни автоперезаписи.
            guard board?.wantsRecognition(candidate) == true else { return }
            Task {
                // План 26: подкаст — не песня: ни шторки «Скачано с YouTube», ни поиска по каталогам.
                let kind = try? await Task.detached(priority: .userInitiated) { try store.trackKind(id: trackID) }.value
                guard kind != .podcast else { return }
                recognition.recognize(trackID: trackID, rawTitle: candidate.title, channel: candidate.artist,
                                      seconds: candidate.durationSeconds)
            }
        }
        recognition.onNotice = { [weak self] text in self?.notice.show(text) }
    }
}
