import Foundation
import Library
import Presentation
import Settings
import Sourcing

extension SettingsKey where Value == String {
    /// «Моя волна» → «Настроить»: режим (`Wave.Mode.rawValue`), по умолчанию «Всё вместе».
    static var waveMode: Self { .init("wave.mode", default: Wave.Mode.mix.rawValue) }
}

/// «Моя волна» (план 18): бесконечное радио по вкусу — затравка из лайков («Мне нравится») и журнала прослушиваний,
/// станция плана 14 (без повторов за сессию, скачанное играет файлом). Режимы «Настроить» — только те, за которыми
/// есть данные: «Любимое» (лайки, свои треки через один), «Новое» (ничего из библиотеки и журнала).
extension AppModel {
    /// Сколько семян отдавать станции (она открывает их по три).
    static let waveSeedLimit = 12

    var waveMode: Wave.Mode {
        get { Wave.Mode(rawValue: settings[.waveMode]) ?? .mix }
        set { settings[.waveMode] = newValue.rawValue }
    }

    /// Включена ли сейчас «Моя волна».
    var isWaveOn: Bool {
        if case .wave = radio.seed { true } else { false }
    }

    /// Волна собирается (старт станции).
    var isWaveLoading: Bool {
        if case .wave = radio.starting { true } else { false }
    }

    /// Есть ли от чего оттолкнуться: лайки или журнал.
    var canStartWave: Bool {
        !lists.shelf.liked.isEmpty || !recentPlays.isEmpty
    }

    /// «Слушать»: волна текущего режима с первой строки. «Новое» сначала читает журнал целиком (вне главного потока).
    func startWave() {
        let mode = waveMode
        guard mode == .fresh else {
            beginRadio(.wave(makeWave(mode, history: nil)), first: nil)
            return
        }
        let store = self.store
        Task {
            do {
                let history = try await Task.detached(priority: .userInitiated) { try store.journalHistory() }.value
                beginRadio(.wave(makeWave(mode, history: history)), first: nil)
            } catch {
                notice.show(ErrorText.describe(error, failed: "Моя волна не включилась"))
            }
        }
    }

    /// Семена и правила волны по режиму. Порядок семян слегка перемешан: каждое «Слушать» — немного другая волна.
    func makeWave(_ mode: Wave.Mode, history: JournalHistory?) -> Wave {
        let liked = likedCandidates()
        let recent = recentCandidates()
        switch mode {
        case .mix:
            let seeds = Self.alternate(Array(recent.prefix(10)).shuffled(), Array(liked.prefix(20)).shuffled())
            return Wave(mode: .mix, seeds: Array(seeds.prefix(Self.waveSeedLimit)))
        case .favorites:
            let own = lists.shelf.liked.compactMap(\.savedTrack).filter { !$0.isPodcast }.map(radioCandidate(for:))
                .shuffled()
            return Wave(mode: .favorites, seeds: Array(liked.shuffled().prefix(Self.waveSeedLimit)), own: own)
        case .fresh:
            let seeds = Self.alternate(Array(recent.prefix(10)).shuffled(), Array(liked.prefix(20)).shuffled())
            var ids = Set(tracks.map(\.sourceKey))
            ids = sources.aliases.expand(ids)
            ids.formUnion(history?.keys ?? [])
            var songs = Set(tracks.map { Wave.song(title: $0.title, artist: $0.artists.first?.name ?? $0.artistName) })
            for song in history?.songs ?? [] { songs.insert(Wave.song(title: song.title, artist: song.artist)) }
            return Wave(mode: .fresh, seeds: Array(seeds.prefix(Self.waveSeedLimit)), excludedIDs: ids,
                        excludedSongs: songs)
        }
    }

    /// Лайки строками, новые первыми: скачанный — как семя радио трека, ожидающий — его строка. План 26: лайкнутый
    /// подкаст — не семя волны.
    private func likedCandidates() -> [Candidate] {
        lists.shelf.liked.compactMap { item in
            if let track = item.savedTrack { return track.isPodcast ? nil : radioCandidate(for: track) }
            guard let pending = item.pendingTrack else { return nil }
            return Candidate(provider: pending.provider, providerID: pending.providerID, title: pending.title,
                             artist: pending.artistName, album: pending.albumTitle,
                             durationSeconds: pending.durationMs / 1_000, thumbnailURL: pending.thumbnailURL,
                             albumBrowseID: pending.albumBrowseID, artists: pending.artists)
        }
    }

    /// Последнее звучавшее строками, свежее первым.
    private func recentCandidates() -> [Candidate] {
        recentPlays.compactMap { recent in
            switch recent.item {
            case .track(let track): track.isPodcast ? nil : radioCandidate(for: track)   // план 26
            case .stream(let stream): JournalCandidates.candidate(for: stream)
            }
        }
    }

    /// Через одного из двух списков, без повторов по id: недавнее, лайк, недавнее…
    static func alternate(_ first: [Candidate], _ second: [Candidate]) -> [Candidate] {
        var seen = Set<String>()
        var result: [Candidate] = []
        for i in 0..<max(first.count, second.count) {
            for list in [first, second] where i < list.count {
                if seen.insert(list[i].id).inserted { result.append(list[i]) }
            }
        }
        return result
    }
}
