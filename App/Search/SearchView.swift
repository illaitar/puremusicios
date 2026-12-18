import Downloader
import Presentation
import Sourcing
import SwiftUI
import UIKit

/// «Поиск»: ищет на лету, пока печатаешь. Сверху «Лучшие совпадения» YouTube Music (исполнитель, альбомы, треки),
/// ниже — остальные треки. Тап по треку — слушать, ⤓ — сохранить, тап по альбому или исполнителю — его страница.
/// Ссылка YouTube вместо текста: трек — строкой «По ссылке», альбом и исполнитель — сразу своей страницей.
struct SearchView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    /// Клавиатура уходит после выбора строки: видны результаты и мини-плеер.
    @FocusState private var searchFocused: Bool
    /// В буфере обмена ссылка: при пустом поле — кнопка «Вставить». Узнаём без чтения буфера (системного запроса нет).
    @State private var clipboardHasLink = false

    var body: some View {
        @Bindable var navigation = app.navigation
        @Bindable var search = app.search
        let top = search.top
        let hasTop = top.artist != nil || !top.albums.isEmpty || !top.tracks.isEmpty
        let videos = search.videos
        let isEmptyQuery = search.query.trimmingCharacters(in: .whitespaces).isEmpty
        let history = app.searchHistory.online
        NavigationStack(path: $navigation.searchPath) {
            List {
                if isEmptyQuery && clipboardHasLink {
                    PasteLinkRow { text in search.query = text }
                        .trackListItem()
                }
                if isEmptyQuery {
                    ShazamSearchRows()
                        .trackListItem()
                    if !history.isEmpty {
                        Section {
                            ForEach(history) { candidate in
                                SearchRow(candidate: candidate) {
                                    searchFocused = false
                                    app.listen(candidate)
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    LikeSwipe(target: .candidate(candidate))
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        app.searchHistory.removeOnline(id: candidate.id)
                                    } label: {
                                        Label("Удалить", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            HStack {
                                Text("История поиска")
                                Spacer()
                                Button("Очистить") {
                                    app.searchHistory.clearOnline()
                                }
                                .font(.footnote.weight(.semibold))
                                .textCase(nil)
                            }
                        }
                    }
                }
                if let link = search.link {
                    Section("По ссылке") {
                        linkRow(link)
                            .trackListItem()
                    }
                }
                if let message = search.message {
                    Text(message).foregroundStyle(.secondary)
                        .trackListItem()
                }
                if hasTop {
                    Section("Лучшие совпадения") {
                        if let artist = top.artist {
                            ArtistRow(artist: artist) {
                                searchFocused = false
                                app.openArtist(.browseID(artist.browseID, name: artist.name))
                            }
                            .trackListItem()
                        }
                        ForEach(top.albums) { album in
                            AlbumRow(album: album) {
                                searchFocused = false
                                app.openAlbum(.ref(album))
                            }
                            .trackListItem()
                        }
                        ForEach(top.tracks) { candidate in
                            row(candidate)
                        }
                    }
                }
                if !search.results.isEmpty {
                    Section {
                        ForEach(search.results) { candidate in
                            row(candidate)
                        }
                    } header: {
                        if hasTop { Text("Треки") }
                    }
                } else if search.isSearching && hasTop {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .trackListItem()
                }
                // Обычные видео YouTube — своей группой под песнями, не вперемешку (план 06, задача 6б).
                if !videos.isEmpty {
                    Section("Видео") {
                        ForEach(videos) { candidate in
                            row(candidate)
                        }
                    }
                } else if let note = search.videoNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                        .trackListItem()
                }
            }
            .trackListStyle()
            .environment(
                \.onSearchInteract,
                isEmptyQuery
                    ? nil
                    : { interaction in
                        if case .online(let candidate) = interaction {
                            app.searchHistory.recordOnline(candidate)
                        }
                    }
            )
            .overlay {
                if search.isSearching && search.results.isEmpty && !hasTop { ProgressView() }
            }
            .navigationTitle("Поиск")
            .toolbar { ShazamToolbarButton() }
            .searchable(text: $search.query, prompt: "Песня, альбом или исполнитель")
            .searchFocused($searchFocused)
            .onSubmit(of: .search) {
                Task { await search.submit() }
            }
            .navigationDestination(for: Route.self) { route in
                RouteView(route: route)
            }
            .onChange(of: search.link) { _, link in
                // Альбом и исполнитель по ссылке — сразу их страница (один раз на вставку; назад — строка «По ссылке»).
                switch link {
                case .album(let browseID)?:
                    searchFocused = false
                    app.openLinkAlbum(browseID: browseID)
                case .artist(let browseID)?:
                    searchFocused = false
                    app.openLinkArtist(browseID: browseID)
                default:
                    break
                }
            }
            .task(id: scenePhase) {
                // Ссылку чаще всего копируют в другом приложении: проверяем при каждом возвращении.
                if scenePhase == .active { await refreshClipboard() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification))
            { _ in
                Task { await refreshClipboard() }
            }
        }
        // Лист «Добавить в плейлист…» у строк поиска, альбомов и исполнителей стека «Поиска».
        .trackMenu()
    }

    @ViewBuilder
    private func linkRow(_ link: SearchModel.LinkResult) -> some View {
        switch link {
        case .opening:
            HStack(spacing: 12) {
                ProgressView()
                Text("Открываю ссылку…").foregroundStyle(.secondary)
            }
        case .track(let candidate):
            row(candidate)
        case .album(let browseID):
            LinkAlbumRow(
                model: app.navigation.linkAlbum?.target == .browseID(browseID)
                    ? app.navigation.linkAlbum : nil
            ) {
                searchFocused = false
                app.openLinkAlbum(browseID: browseID)
            }
        case .artist(let browseID):
            LinkArtistRow(
                model: app.navigation.linkArtist?.target == .browseID(browseID, name: nil)
                    ? app.navigation.linkArtist : nil
            ) {
                searchFocused = false
                app.openLinkArtist(browseID: browseID)
            }
        case .failed(let message):
            Text(message).foregroundStyle(.secondary)
        }
    }

    /// Есть ли в буфере ссылка — по шаблону, без чтения содержимого (iOS не спрашивает разрешения).
    private func refreshClipboard() async {
        let board = UIPasteboard.general
        guard board.hasStrings || board.hasURLs else {
            clipboardHasLink = false
            return
        }
        let found = (try? await board.detectedPatterns(for: [\.probableWebURL])) ?? []
        clipboardHasLink = found.contains(\.probableWebURL)
    }

    private func row(_ candidate: Candidate) -> some View {
        SearchRow(candidate: candidate) {
            searchFocused = false
            app.searchHistory.recordOnline(candidate)
            app.listen(candidate)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            LikeSwipe(target: .candidate(candidate))
        }
    }
}

/// «В буфере ссылка» и системная кнопка «Вставить»: она читает буфер по нажатию, без запроса на доступ.
private struct PasteLinkRow: View {
    let onPaste: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("В буфере ссылка").lineLimit(1)
                Text("Трек, альбом или исполнитель").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in onPaste(text) }
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.capsule)
        }
    }
}

/// Альбом по ссылке: пока грузится — «Собираю альбом…», потом как строка альбома. Тап — его страница.
private struct LinkAlbumRow: View {
    let model: AlbumModel?
    let onTap: () -> Void

    var body: some View {
        if case .loaded(let details) = model?.state {
            AlbumRow(album: details.ref, onTap: onTap)
        } else {
            Button(action: onTap) {
                HStack(spacing: 12) {
                    CoverImage(
                        artwork: nil, size: TrackRowStyle.artwork,
                        cornerRadius: TrackRowStyle.artworkRadius)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Альбом по ссылке").font(TrackRowStyle.titleFont).lineLimit(1)
                        Text(status).font(TrackRowStyle.subtitleFont).foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var status: String {
        switch model?.state {
        case .notFound: "Альбом не найден на YouTube Music"
        case .failed(let message): message
        default: "Собираю альбом…"
        }
    }
}

/// Исполнитель по ссылке: пока грузится — «Открываю исполнителя…», потом имя и фото. Тап — его страница.
private struct LinkArtistRow: View {
    let model: ArtistModel?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                CoverImage(
                    artwork: model?.page?.photoURL.map { .remote($0) }, size: TrackRowStyle.artwork
                )
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(model?.page?.name ?? "Исполнитель по ссылке").font(TrackRowStyle.titleFont)
                        .lineLimit(1)
                    Text(status).font(TrackRowStyle.subtitleFont).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var status: String {
        switch model?.state {
        case .loaded(let page): page.audience ?? "Исполнитель"
        case .notFound: "Исполнитель не найден на YouTube Music"
        case .failed(let message): message
        default: "Открываю исполнителя…"
        }
    }
}

/// Исполнитель в «Лучших совпадениях»: круглая фотография. Тап — страница исполнителя.
private struct ArtistRow: View {
    let artist: SuggestedArtist
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                CoverImage(
                    artwork: artist.thumbnailURL.map { .remote($0) }, size: TrackRowStyle.artwork
                )
                .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(artist.name).font(TrackRowStyle.titleFont).lineLimit(1)
                    Text("Исполнитель").font(TrackRowStyle.subtitleFont).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Открыть исполнителя")
    }
}

/// Альбом в «Лучших совпадениях»: «Альбом · Radiohead · 1997». Тап — страница альбома.
private struct AlbumRow: View {
    let album: AlbumRef
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                CoverImage(
                    artwork: album.thumbnailURL.map { .remote($0) }, size: TrackRowStyle.artwork,
                    cornerRadius: TrackRowStyle.artworkRadius)
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title).font(TrackRowStyle.titleFont).lineLimit(1)
                    Text(subtitle).font(TrackRowStyle.subtitleFont).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Открыть альбом")
    }

    private var subtitle: String {
        let kind =
            switch album.kind {
            case .album: "Альбом"
            case .single: "Сингл"
            case .ep: "EP"
            }
        return [kind, album.artist, album.year.map(String.init)].compactMap { $0 }.joined(
            separator: " · ")
    }
}

/// Строка кандидата: обложка, название, подпись, ⤓ / кольцо со стопом / ✓. Тап — слушать (скачанный — из библиотеки).
/// Своё состояние (сохранение, поток, плеер) строка читает сама: ход загрузки одного трека не трогает соседей.
struct SearchRow: View {
    let candidate: Candidate
    /// Страница исполнителя: стрелка места и прослушивания перед подписью (`PopularityLine`); nil — обычная подпись.
    var popularity: TrackPopularity?
    let onListen: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let playing =
            player.nowPlaying?.id == candidate.id
            || player.current?.sourceKey == app.libraryKey(for: candidate)
        TrackListRow(
            leading: .artwork(candidate.thumbnailURL.map { .remote($0) }), title: candidate.title,
            subtitle: popularity == nil ? Formatting.subtitle(candidate) : nil,
            playback: TrackRowPlayback(current: playing, isPlaying: player.isPlaying),
            resolving: app.listening.pending?.id == candidate.id, action: onListen
        ) {
            if let popularity {
                PopularityLine(popularity: popularity, subtitle: Formatting.subtitle(candidate))
            }
            if let error = app.listening.error(for: candidate) {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            SaveCaption(candidate: candidate)
        } trailing: {
            SaveControl(candidate: candidate)
                .frame(width: TrackRowStyle.hit, height: TrackRowStyle.hit)
        }
        .accessibilityHint(
            app.isSaved(candidate) ? "Играть из библиотеки" : "Слушать без сохранения"
        )
        .contextMenu {
            CandidateMenuItems(candidate: candidate)
        }
    }
}
