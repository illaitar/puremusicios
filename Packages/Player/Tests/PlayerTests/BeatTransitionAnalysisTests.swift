import Testing
@testable import Player

struct BeatTransitionAnalysisTests {
    let queue = ["youtube:first", "youtube:second", "soundcloud:third", "youtube:fourth", "youtube:fifth"].map {
        QueueEntry(.stream(StreamRequest(id: $0, title: $0, artist: nil, durationSeconds: nil, artworkURL: nil)))
    }

    @Test func ordinaryQueueDoesNotRequestAnalysis() {
        let videos = QueueEntry.videoIDsForBeatTransitions(in: queue, from: 0, repeatMode: .off) { _, _ in false }
        #expect(videos.isEmpty)
    }

    @Test func radioBoundaryUsesBothTracks() {
        let videos = QueueEntry.videoIDsForBeatTransitions(in: queue, from: 0, repeatMode: .off) { _, incoming in
            incoming.slot == queue[1].slot
        }
        #expect(videos == ["first", "second"])
    }

    @Test func shuffledWindowSkipsTransitionsAcrossUnsupportedProviders() {
        let videos = QueueEntry.videoIDsForBeatTransitions(in: queue, from: 0, repeatMode: .off) { _, _ in true }
        #expect(videos == ["first", "second"])
    }

    @Test func shuffledWindowLimitsLookahead() {
        let allYouTube = (0..<5).map { index in
            QueueEntry(.stream(StreamRequest(id: "youtube:\(index)", title: "\(index)", artist: nil,
                                            durationSeconds: nil, artworkURL: nil)))
        }
        let videos = QueueEntry.videoIDsForBeatTransitions(in: allYouTube, from: 0, repeatMode: .off) { _, _ in true }
        #expect(videos == ["0", "1", "2", "3"])
    }

    @Test func repeatAllWrapsWithoutRequestingDuplicates() {
        let videos = QueueEntry.videoIDsForBeatTransitions(in: Array(queue.prefix(2)), from: 1, repeatMode: .all) { _, _ in true }
        #expect(videos == ["second", "first"])
    }

    @Test func repeatOneAndEndOfQueueDoNotRequestAnalysis() {
        #expect(QueueEntry.videoIDsForBeatTransitions(in: queue, from: 0, repeatMode: .one) { _, _ in true }.isEmpty)
        #expect(QueueEntry.videoIDsForBeatTransitions(in: queue, from: 4, repeatMode: .off) { _, _ in true }.isEmpty)
    }
}
