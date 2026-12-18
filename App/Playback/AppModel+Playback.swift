import Library
import Player
import Presentation
import Sourcing

extension AppModel {
    /// Играть библиотеку с позиции index. Недобытый поток отменяется: он не должен перебить выбор.
    /// Своё — станция радио кончается.
    func play(_ tracks: [LibraryTrack], startAt index: Int) {
        listening.cancel()
        leaveRadio()
        let player = self.player
        Task { await player.play(tracks, startAt: index) }
    }

    /// Нажатие на строку кандидата (не на ⤓): скачанный трек (и строка, сохранённая с другого источника) играет
    /// из библиотеки, остальное — потоком из источника, который выбрал StreamRouter.
    func listen(_ candidate: Candidate) {
        leaveRadio()
        if let track = libraryState.tracksBySourceKey[libraryKey(for: candidate)] {
            // План 26: скачанный подкаст — один, с места остановки; музыка — библиотекой с него.
            if track.isPodcast {
                playPodcast(track)
            } else if let music = libraryState.musicIndexByID[track.id] {
                play(tracks, startAt: music)
            }
            return
        }
        // Поток прослушки может стать элементом очереди: «Назад» к нему добывает ссылку заново.
        streamCandidates[candidate.id] = candidate
        listening.listen(candidate)
    }

    /// Строка, поток которой сейчас играет: из прослушки или из очереди.
    var playingStreamCandidate: Candidate? {
        guard let info = player.nowPlaying, info.isStream else { return nil }
        if let candidate = listening.current, candidate.id == info.id { return candidate }
        return streamCandidates[info.id]
    }

    // MARK: - Очередь (план 16)

    /// «Играть следующим» / «В конец очереди» для трека библиотеки.
    func queue(_ track: LibraryTrack, _ placement: QueuePlacement) {
        put(.track(track), title: track.title, placement)
    }

    /// То же для строки: скачанная (и сохранённая с другого источника) — файлом, иначе — потоком; ссылка добудется,
    /// когда он станет следующим. saved — трек, найденный страницей альбома (LibraryMatch).
    func queue(_ candidate: Candidate, _ placement: QueuePlacement, saved: LibraryTrack? = nil) {
        if let track = saved ?? libraryState.tracksBySourceKey[libraryKey(for: candidate)] {
            queue(track, placement)
            return
        }
        streamCandidates[candidate.id] = candidate
        put(.stream(StreamRequest(candidate)), title: candidate.title, placement)
    }

    private func put(_ content: QueueEntry.Content, title: String, _ placement: QueuePlacement) {
        // Ничего не играет — поставленное заиграет: недобытый поток прослушки не должен его перебить.
        if player.isIdle { listening.cancel() }
        let player = self.player
        Task {
            switch placement {
            case .next: await player.playNext(content)
            case .last: await player.enqueue(content)
            }
        }
        notice.show(placement.toast(title))
    }

    /// Потоки в очереди плеера берут ссылку тем же путём, что прослушка: тихий выбор источника, кэш пре-резолва.
    /// Причина сбоя — те же слова, что у прослушки.
    func connectQueueStreams() {
        let streams = sources.streams
        let search = sources.search
        let preferences = sources.preferences
        player.streamLinks = StreamLinks(
            resolve: { [weak self] request in
                guard let self else { throw CancellationError() }
                return try await self.queueStreamLink(request, allowPriorityLookup: true)
            },
            forget: { [weak self] request in
                guard let candidate = self?.queueStreamCandidate(request) else { return }
                streams.forget(candidate)
            },
            // Свой движок: поток стал следующим за играющим треком — ссылка в кэш заранее, тем же пре-резолвом,
            // что у верхних строк поиска (только YouTube); стык берёт её из кэша.
            prefetch: { [weak self] request in
                guard let candidate = self?.streamCandidates[request.id] else { return }
                await search.prefetchStream(providerID: candidate.providerID)
            },
            youtubeCache: { [weak self] request in
                guard preferences.current.isActive(.youtube) else { return .disabled }
                guard let candidate = self?.queueStreamCandidate(request) else { return .first }
                return streams.router.prefersCachedYouTube(for: candidate) ? .first : .fallback
            },
            didUseYouTubeCache: { [weak self] request in
                if let candidate = self?.queueStreamCandidate(request) {
                    streams.markCachedYouTube(candidate)
                }
            },
            deferUntilStart: { [weak self] request in
                guard let candidate = self?.queueStreamCandidate(request) else { return false }
                return streams.router.needsPriorityLookup(for: candidate)
            },
            resolveAhead: { [weak self] request in
                guard let self else { throw CancellationError() }
                return try await self.queueStreamLink(request, allowPriorityLookup: false)
            },
            retryAtStart: { preferences.current.priorityOrder != nil },
            refreshYouTube: { videoID in try await streams.refreshYouTube(videoID) })
    }

    private func queueStreamLink(_ request: StreamRequest, allowPriorityLookup: Bool) async throws
        -> StreamLink
    {
        guard let candidate = queueStreamCandidate(request) else {
            throw PlayerError.streamFailed(id: request.id, network: false)
        }
        do {
            let route = try await sources.streams.resolveRoute(
                candidate, allowPriorityLookup: allowPriorityLookup)
            let stream = route.stream
            return StreamLink(
                url: stream.url, durationSeconds: stream.durationSeconds,
                fromCache: stream.fromCache, bytes: stream.bytes, provider: route.provider)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PlayerError.streamUnavailable(id: request.id, reason: ErrorText.stream(error))
        }
    }

    private func queueStreamCandidate(_ request: StreamRequest) -> Candidate? {
        streamCandidates[request.id] ?? listening.current.flatMap { $0.id == request.id ? $0 : nil }
    }
}
