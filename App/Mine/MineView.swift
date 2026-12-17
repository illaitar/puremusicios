import SwiftUI
import Core
import Library
import Presentation
import Sourcing

/// «Моё» (план 16, решение 11; по образцу «Коллекции» Яндекс Музыки — решение пользователя 2026-12-08): заголовок по
/// центру, слева «＋» (импорт файлов), справа лупа — поиск по библиотеке (план 03) отдельным экраном. Корень —
/// «Моя волна по коллекции», «Мне нравится», «Мой <год>», «Любимые исполнители», «Ещё у вас в коллекции»
/// (`CollectionSections`). Экраны строк («Мне нравится», «Плейлисты», «Исполнители», «Альбомы», «Треки») — как были.
struct MineView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationStack(path: $app.minePath) {
            MineRoot()
                .navigationTitle("Моё")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { ImportButton() }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink {
                            MineSearchScreen()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("Поиск в «Моё»")
                    }
                }
                .navigationDestination(for: Route.self) { route in
                    RouteView(route: route)
                }
                .modifier(LabEntry())
        }
        .trackMenu()
        #if DEBUG
        .modifier(DemoEditHost())
        #endif
    }
}

/// Корень: разделы «Коллекции» на чёрном. Пустая библиотека — та же заглушка «Пока пусто». Итоги этого и прошлого
/// года считаются здесь (журнал — вне главного потока), разделы берут их из кэша `StatsBoard`.
private struct MineRoot: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let shelf = app.lists.shelf
        // Пусто — нет ни треков, ни подкастов, ни загрузок, ни лайкнутых (и ожидающих), ни плейлистов.
        let empty = app.tracks.isEmpty && app.podcasts.isEmpty && app.board.active.isEmpty && shelf.liked.isEmpty
            && shelf.playlists.isEmpty
        let stats = app.stats
        let year = stats.currentPeriod(.year)
        if empty {
            ContentUnavailableView("Пока пусто", systemImage: "music.note",
                                   description: Text(app.libraryError ?? app.deleteError
                                                     ?? "Найди песню во вкладке «Поиск» и нажми ⤓"))
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let error = app.libraryError ?? app.lists.readError {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.red)
                                .padding(.horizontal, CollectionLayout.inset)
                                .padding(.bottom, 12)
                        }
                        CollectionWaveButton()
                            .padding(.horizontal, CollectionLayout.inset)
                            .padding(.top, 4)
                        LikedSection()
                            .padding(.top, 44)
                            .id(MineAnchor.liked)
                        YearSection(period: year)
                            .padding(.top, CollectionLayout.sectionGap)
                            .id(MineAnchor.year)
                        FavoriteArtistsSection(period: year)
                            .id(MineAnchor.artists)
                        MoreInCollection()
                            .padding(.top, CollectionLayout.sectionGap)
                            .id(MineAnchor.more)
                    }
                    .padding(.bottom, 32)
                }
                .background(Color.black)
                #if DEBUG
                .task { await DemoLibrary.scrollMine(proxy) }
                #endif
            }
            .task { await stats.refresh() }
            .task(id: stats.revision) {
                await stats.report(for: year)
                if let previous = year.previous(calendar: stats.calendar) { await stats.report(for: previous) }
            }
        }
    }
}

/// Разделы корня — для прокрутки к ним (демо Симулятора).
enum MineAnchor: String {
    case liked, year, artists, more
}

/// «Недавно добавленные» (план 16): сетка в три колонки, новые первыми. С корня — плиткой «Ещё у вас в коллекции».
struct RecentlyAddedScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let recent = MineModel.recent(albums: app.albums, tracks: app.tracks, limit: 60)
        ScrollView {
            RecentGrid(items: recent)
                .padding(.horizontal, CollectionLayout.inset)
                .padding(.bottom, 24)
        }
        .background(Color.black)
        .navigationTitle("Недавно добавленные")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// «Недавно добавленные»: сетка в три колонки. Альбом — его страница, трек — играть «Треки» с него.
private struct RecentGrid: View {
    let items: [RecentItem]
    @Environment(AppModel.self) private var app
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(items) { item in
                Button {
                    open(item)
                } label: {
                    RecentTile(item: item)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
    }

    private func open(_ item: RecentItem) {
        switch item {
        case .album(let album):
            app.openLibraryAlbum(album)
        case .track(let track):
            if let index = app.tracks.firstIndex(where: { $0.id == track.id }) {
                app.play(app.tracks, startAt: index)
            }
        }
    }
}

private struct RecentTile: View {
    let item: RecentItem

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ArtworkSquare(artwork: artwork, cornerRadius: 6)
            Text(title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.top, 6)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(hint)
    }

    private var artwork: Artwork? {
        switch item {
        case .album(let album): album.coverSHA256.map { .library(sha256: $0) }
        case .track(let track): track.coverSHA256.map { .library(sha256: $0) }
        }
    }

    private var title: String {
        switch item {
        case .album(let album): album.title
        case .track(let track): track.title
        }
    }

    private var subtitle: String {
        switch item {
        case .album(let album): MineModel.caption(album)
        case .track(let track): track.artistName ?? "Неизвестный исполнитель"
        }
    }

    private var hint: String {
        switch item {
        case .album: "Открыть альбом"
        case .track: "Играть"
        }
    }
}

/// Экран строки корня в стеке «Моё».
struct MineScreen: View {
    let row: MineRow

    var body: some View {
        switch row {
        case .liked: LikedScreen()
        case .playlists: PlaylistsScreen()
        case .artists: MineArtists().navigationTitle("Исполнители")
        case .albums: MineAlbums().navigationTitle("Альбомы")
        case .tracks: MineTracks().navigationTitle("Треки")
        }
    }
}

/// Экран «Треки» в стеке «Моё» (план 16): идущие загрузки, потом библиотека. Тап — играть список с этого трека,
/// «⋯» — меню трека, свайп влево — удалить сразу (дополнение 1 к контракту раунда 2).
/// План 27: «Сортировка» в панели, чипы фильтров и свой поиск — всё одним запросом к базе (`observeSortedTracks`);
/// играется список в том порядке, в каком он на экране. Загрузки — только без поиска и фильтров.
private struct MineTracks: View {
    @Environment(AppModel.self) private var app
    @State private var search = ""
    @State private var fuzzy = SortedTrackSearch()
    /// Последний ответ базы и запрос, на который он.
    @State private var sorted: [SortedTrack]?
    @State private var sortedFor: TrackQuery?
    @State private var sortError: String?
    @State private var coverage: AnalysisCoverage?

    var body: some View {
        let sorting = app.sorting
        let choice = sorting.choice(for: .tracks)
        let filters = sorting.filters(for: SortScreen<TrackSortKey>.tracks.id, as: TrackFilter.self)
        // План 26: «Треки» — только музыка (`app.tracks` — тоже), подкасты — свой раздел.
        // Поиск идёт через `SortedTrackSearch` (нечёткий, с сортировкой по релевантности), база держит фильтры и сортировку.
        let dbQuery = TrackQuery(sort: choice, filters: filters, search: "", kind: .music)
        let isSearching = FuzzySearch.Index.isQuery(search)
        let narrowed = isSearching || !filters.isEmpty
        // Пока база не ответила: без сужения — тот же список из памяти (порядок по умолчанию совпадает).
        let baseRows = sorted ?? (!filters.isEmpty || choice != SortScreen<TrackSortKey>.tracks.defaultChoice
                                  ? [] : app.tracks.map { SortedTrack(track: $0) })
        let rows = isSearching ? fuzzy.narrow(baseRows) : baseRows
        let note = coverage.flatMap { SortText.analysisNote($0, key: choice.key) }
        let downloads = narrowed ? [] : app.board.active
        let empty = app.tracks.isEmpty && app.board.active.isEmpty
        List {
            // Пустой список — причины говорит заглушка ниже, не дублируем.
            if !empty, let error = app.libraryError ?? sortError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .trackListItem()
            }
            if !empty, let error = app.deleteError {
                Button(error) { app.clearDeleteError() }
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityHint("Скрыть")
                    .trackListItem()
            }
            if !app.tracks.isEmpty {
                FilterChips(all: TrackFilter.allCases, selected: filters, title: \.title) { filter in
                    sorting.set(filters: filters.symmetricDifference([filter]), for: SortScreen<TrackSortKey>.tracks.id)
                }
            }
            if !narrowed, app.downloadJobs.paused, app.downloadJobs.counts.total > 0 {
                Button("Продолжить загрузки") { Task { await app.downloadJobs.resume() } }
            }
            if !downloads.isEmpty {
                Section {
                    ForEach(downloads) { candidate in
                        DownloadRow(candidate: candidate)
                    }
                } header: {
                    HStack {
                        Text("Загрузки · \(downloads.count)")
                        Spacer()
                        Button("Остановить все") {
                            app.downloadJobs.stopAll()
                            app.backgroundDownloads.stopAll()
                            app.board.stopAll()
                        }
                            .font(.footnote.weight(.semibold))
                            .textCase(nil)
                    }
                }
            }
            Section {
                if let note, !rows.isEmpty {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .trackListItem()
                }
                ForEach(rows) { row in
                    // Подпись — только у ответа на этот ключ: у прошлого ответа нужных полей нет.
                    TrackRow(track: row.track,
                             detail: sortedFor?.sort.key == choice.key ? SortText.detail(row, key: choice.key) : nil) {
                        if let index = rows.firstIndex(where: { $0.id == row.id }) {
                            app.play(rows.map(\.track), startAt: index)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            app.delete(trackID: row.id)
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        LikeSwipe(target: .track(row.id))
                    }
                }
            } header: {
                if !downloads.isEmpty && !rows.isEmpty { Text("Треки") }
            }
        }
        .trackListStyle()
        .animation(.default, value: downloads.map(\.id))
        .searchable(text: $search, prompt: "Поиск в треках")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                SortMenu(screen: .tracks, note: note)
            }
        }
        .overlay {
            if empty {
                ContentUnavailableView("Пока пусто", systemImage: "music.note",
                                       description: Text(app.libraryError ?? app.deleteError
                                                         ?? "Найди песню во вкладке «Поиск» и нажми ⤓"))
            } else if isSearching, fuzzy.foundOrder != nil, rows.isEmpty {
                ContentUnavailableView.search(text: search)
            } else if !isSearching, sortedFor == dbQuery, rows.isEmpty, !filters.isEmpty {
                ContentUnavailableView {
                    Label("Ничего не подходит", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Под выбранные фильтры не подходит ни один трек")
                } actions: {
                    Button("Сбросить фильтры") {
                        sorting.set(filters: Set<TrackFilter>(), for: SortScreen<TrackSortKey>.tracks.id)
                    }
                }
            }
        }
        .onChange(of: search) { _, now in
            fuzzy.type(now)
        }
        .onChange(of: baseRows.map(\.id)) { _, _ in
            fuzzy.index(baseRows)
        }
        .task(id: dbQuery) {
            fuzzy.index(baseRows)
            let store = app.store
            await RetryingObservation.run({ store.observeSortedTracks(dbQuery) },
                                          onValue: { value in
                                              sorted = value
                                              sortedFor = dbQuery
                                              fuzzy.index(value)
                                          },
                                          onError: { error in
                                              sortError = error.map {
                                                  ErrorText.describe($0, failed: "Треки не сортируются")
                                              }
                                          })
        }
        .task(id: choice.key.needsAnalysis) {
            guard choice.key.needsAnalysis else { return }
            let store = app.store
            await RetryingObservation.run({ store.observeAnalysisCoverage() },
                                          onValue: { coverage = $0 }, onError: { _ in })
        }
    }
}

/// Трек библиотеки: обложка (или номер в альбоме), название, исполнитель, «⋯». Тап по строке — играть.
/// Играющий — подложка и жёлтая точка на обложке (`TrackListRow`).
struct TrackRow: View {
    let track: LibraryTrack
    var number: Int?
    /// План 27: то, по чему отсортирован список (BPM, тональность, прослушивания), — после исполнителя.
    var detail: String?
    let onPlay: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let subtitle = number == nil
            ? [track.artistName ?? "Неизвестный исполнитель", detail].compactMap { $0 }.joined(separator: " · ")
            : Formatting.duration(track.durationMs / 1000)
        TrackListRow(leading: number.map { .number($0) } ?? .artwork(track.coverSHA256.map { .library(sha256: $0) }),
                     title: track.title,
                     subtitle: subtitle,
                     playback: TrackRowPlayback(current: player.current?.id == track.id, isPlaying: player.isPlaying),
                     action: onPlay) {
            EmptyView()
        } trailing: {
            TrackMenuButton(track: track)
        }
        .accessibilityHint("Играть")
        .contextMenu {
            TrackMenuItems(track: track)
        }
    }
}

/// Идущая загрузка: обложка, название, исполнитель и этап, кольцо со «стопом».
private struct DownloadRow: View {
    let candidate: Candidate
    @Environment(AppModel.self) private var app

    var body: some View {
        let status = app.board.entry(for: candidate.id).status
        TrackListRow(leading: .artwork(candidate.thumbnailURL.map { .remote($0) }), title: candidate.title,
                     action: nil) {
            Text(caption(status))
                .font(TrackRowStyle.subtitleFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .monospacedDigit()
        } trailing: {
            if case .active(let state) = status {
                StopRing(state: state) { app.board.stop(candidate) }
            }
        }
    }

    private func caption(_ status: SaveStatus?) -> String {
        let stage = if case .active(let state) = status { Formatting.stage(state) } else { "" }
        return [candidate.artist, stage].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// «Альбомы»: сетка в две колонки — обложка, название, «Исполнитель · год».
/// План 27: «Сортировка» в панели — порядок из базы (`observeSortedAlbums`).
private struct MineAlbums: View {
    @Environment(AppModel.self) private var app
    @State private var sorted: [LibraryAlbum]?
    @State private var sortError: String?
    private let columns = [GridItem(.flexible(), spacing: 16, alignment: .top),
                           GridItem(.flexible(), spacing: 16, alignment: .top)]

    var body: some View {
        let choice = app.sorting.choice(for: .albums)
        // Пока база не ответила — альбомы из памяти (их порядок — по умолчанию).
        let albums = sorted ?? app.albums
        ScrollView {
            if let error = sortError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(albums) { album in
                    Button {
                        app.openLibraryAlbum(album)
                    } label: {
                        AlbumTile(album: album)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                SortMenu(screen: .albums)
            }
        }
        .overlay {
            if app.albums.isEmpty {
                ContentUnavailableView("Альбомов пока нет", systemImage: "square.stack",
                                       description: Text("Скачай альбом или трек из альбома — он появится здесь"))
            }
        }
        .task(id: choice) {
            let store = app.store
            await RetryingObservation.run({ store.observeSortedAlbums(choice) },
                                          onValue: { sorted = $0 },
                                          onError: { error in
                                              sortError = error.map {
                                                  ErrorText.describe($0, failed: "Альбомы не сортируются")
                                              }
                                          })
        }
    }
}

private struct AlbumTile: View {
    let album: LibraryAlbum

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ArtworkSquare(artwork: album.coverSHA256.map { .library(sha256: $0) })
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
            Text(album.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .padding(.top, 8)
            Text(MineModel.caption(album))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.top, 1)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Открыть альбом")
    }
}

/// Вход в Лабораторию — только в Debug-сборке.
private struct LabEntry: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    LabView()
                } label: {
                    Image(systemName: "flask")
                }
                .accessibilityLabel("Лаборатория")
            }
        }
        #else
        content
        #endif
    }
}
