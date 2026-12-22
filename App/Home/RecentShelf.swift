import SwiftUI
import Library
import Presentation

/// «Недавнее» на Главной (план 03, G10): последнее звучавшее без повторов из журнала, ряд квадратных обложек и «Все».
/// Журнал пуст — недавно добавленные в библиотеку (настоящие данные, не заглушка), «Все» ведёт в «Моё».
struct RecentShelf: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let recent = app.recentPlays
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                header("Недавнее") {
                    NavigationLink("Все") { RecentScreen() }
                }
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(recent.prefix(12).enumerated()), id: \.element.id) { index, item in
                            Button {
                                app.playRecent(recent, startAt: index)
                            } label: {
                                ShelfTile(artwork: item.artwork, title: item.title,
                                          subtitle: item.artist ?? "Неизвестный исполнитель")
                            }
                            .buttonStyle(.plain)
                            .contextMenu { RecentMenuItems(item: item) }
                            .accessibilityHint("Играть")
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
            }
        } else if let error = app.recentError {
            VStack(alignment: .leading, spacing: 12) {
                header("Недавнее") { EmptyView() }
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }
        } else {
            AddedShelf()
        }
    }

    private func header(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.bold())
            Spacer()
            trailing().font(.subheadline)
        }
        .padding(.horizontal, 20)
    }
}

/// Журнал ещё пуст: недавно добавленные — альбомы и треки вне альбомов, как в «Моё».
private struct AddedShelf: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let items = MineModel.recent(albums: app.albums, tracks: app.tracks)
        if items.isEmpty {
            Text("Здесь появится то, что ты слушаешь.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Недавно добавленные").font(.title3.bold())
                    Spacer()
                    Button("Все") {
                        app.navigation.minePath = []
                        app.navigation.tab = .mine
                    }
                    .font(.subheadline)
                }
                .padding(.horizontal, 20)
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { item in
                            Button {
                                open(item)
                            } label: {
                                ShelfTile(artwork: artwork(item), title: title(item), subtitle: subtitle(item))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func open(_ item: RecentItem) {
        switch item {
        case .album(let album):
            app.navigation.tab = .mine
            app.openLibraryAlbum(album)
        case .track(let track):
            if let index = app.tracks.firstIndex(where: { $0.id == track.id }) {
                app.play(app.tracks, startAt: index)
            }
        }
    }

    private func artwork(_ item: RecentItem) -> Artwork? {
        switch item {
        case .album(let album): album.coverSHA256.map { .library(sha256: $0) }
        case .track(let track): track.coverSHA256.map { .library(sha256: $0) }
        }
    }

    private func title(_ item: RecentItem) -> String {
        switch item {
        case .album(let album): album.title
        case .track(let track): track.title
        }
    }

    private func subtitle(_ item: RecentItem) -> String {
        switch item {
        case .album(let album): MineModel.caption(album)
        case .track(let track): track.artistName ?? "Неизвестный исполнитель"
        }
    }
}

/// Плитка полки: квадратная обложка 108 pt со скруглением 14, название и подпись.
struct ShelfTile: View {
    let artwork: Artwork?
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ArtworkSquare(artwork: artwork, cornerRadius: 14)
                .frame(width: 108, height: 108)
            Text(title)
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .padding(.top, 8)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.top, 2)
        }
        .frame(width: 108, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// «Недавнее» целиком: всё из журнала (до 50), свежее первым. Тап — очередь из «Недавнего» с этой строки.
struct RecentScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let recent = app.recentPlays
        let player = app.player
        List {
            ForEach(Array(recent.enumerated()), id: \.element.id) { index, item in
                TrackListRow(leading: .artwork(item.artwork), title: item.title, subtitle: item.caption,
                             playback: TrackRowPlayback(current: player.nowPlaying?.id == item.id,
                                                        isPlaying: player.isPlaying),
                             action: { app.playRecent(recent, startAt: index) }) {
                    EmptyView()
                } trailing: {
                    if item.hasMenu {
                        RowMenuButton { RecentMenuItems(item: item) }
                    }
                }
                .contextMenu { RecentMenuItems(item: item) }
                .accessibilityHint("Играть")
            }
        }
        .trackListStyle()
        .overlay {
            if recent.isEmpty {
                ContentUnavailableView("Пока ничего", systemImage: "clock",
                                       description: Text(app.recentError ?? "Здесь появится то, что ты слушаешь"))
            }
        }
        .navigationTitle("Недавнее")
    }
}

/// Долгое нажатие на «Недавнем»: у трека — меню трека, у потока — радио, ♥ и плейлист.
private struct RecentMenuItems: View {
    let item: RecentPlay

    var body: some View {
        switch item.item {
        case .track(let track):
            TrackMenuItems(track: track)
        case .stream(let stream):
            if let candidate = JournalCandidates.candidate(for: stream) {
                QueueMenuItems(subject: .candidate(candidate, saved: nil))
                RadioMenuItem(seed: .candidate(candidate))
                LikeMenuItem(target: .candidate(candidate))
                AddToPlaylistMenuItem(target: .candidate(candidate), title: candidate.title)
            }
        }
    }
}

extension RecentPlay {
    /// Есть что показать в меню строки: трек — всегда, поток — если из него собирается строка поиска.
    var hasMenu: Bool {
        switch item {
        case .track: true
        case .stream(let stream): JournalCandidates.candidate(for: stream) != nil
        }
    }

    /// Обложка: файл библиотеки или картинка потока.
    var artwork: Artwork? {
        switch item {
        case .track(let track): track.coverSHA256.map { .library(sha256: $0) }
        case .stream(let stream): stream.artworkURL.map { .remote($0) }
        }
    }

    /// «Кино» у трека, «Кино · поток» у потока.
    var caption: String {
        let artist = artist ?? "Неизвестный исполнитель"
        if case .stream = item { return artist + " · поток" }
        return artist
    }
}
