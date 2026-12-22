import SwiftUI
import Core
import Library
import Presentation
import Settings
import Sourcing

/// Разделы корня «Моё» по ритму «Коллекции» Яндекс Музыки (решение пользователя 2026-12-08): кнопка «Моя волна по
/// коллекции», «Мне нравится» и «Мой <год>» — шапка с картинкой и листаемые колонки по три строки, «Любимые
/// исполнители» — крупные круги, «Ещё у вас в коллекции» — плитки в две колонки. Картинки — свои (`CollectionArt`).
enum CollectionLayout {
    /// Поля экрана слева и справа.
    static let inset: CGFloat = 16
    /// Сколько следующей колонки видно справа: колонка уже экрана на столько.
    static let peek: CGFloat = 40
    /// Между разделами.
    static let sectionGap: CGFloat = 44
    /// От шапки раздела до его строк.
    static let headerGap: CGFloat = 12
}

/// Шапка раздела: картинка слева (необязательно), крупный жирный заголовок с шевроном и серая подпись.
struct CollectionHeader<Art: View>: View {
    let title: String
    var subtitle: String?
    var chevron = true
    @ViewBuilder var art: Art
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 24

    var body: some View {
        HStack(spacing: 18) {
            art
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.system(size: titleSize, weight: .heavy))
                        .tracking(-0.6)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if chevron {
                        Image(systemName: "chevron.right")
                            .font(.system(size: titleSize * 0.68, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                if let subtitle {
                    Text(subtitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, CollectionLayout.inset)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension CollectionHeader where Art == EmptyView {
    init(title: String, subtitle: String? = nil, chevron: Bool = true) {
        self.init(title: title, subtitle: subtitle, chevron: chevron) { EmptyView() }
    }
}

/// Листаемые колонки по три строки общего вида (`TrackListRow`): колонка уже экрана на `peek`, следующая видна справа;
/// прокрутка встаёт по колонкам.
struct PagedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var perColumn = 3
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        let columns = stride(from: 0, to: items.count, by: perColumn).map {
            Array(items[$0..<min($0 + perColumn, items.count)])
        }
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 0) {
                ForEach(columns, id: \.first!.id) { column in
                    VStack(spacing: 0) {
                        ForEach(column) { row($0) }
                    }
                    .containerRelativeFrame(.horizontal) { length, _ in
                        columns.count > 1 ? length - CollectionLayout.peek : length
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
    }
}

// MARK: - «Моя волна по коллекции»

/// Широкая золотая капсула: «Моя волна по коллекции» и «▶ Моё». Фон — живое поле «Моей волны» (`WaveField`) поверх
/// золота: тёмное поля оставляет золото, светлые полосы — светлее. Играет — «❚❚», тап — пауза и продолжение.
struct CollectionWaveButton: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var shown = false
    @State private var inScroll = true
    @ScaledMetric(relativeTo: .title) private var height: CGFloat = 66
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 25

    var body: some View {
        let on = app.isCollectionWaveOn
        let playing = on && app.player.isPlaying
        let enabled = on || app.canStartCollectionWave
        Button {
            if on {
                app.player.togglePlayPause()
            } else {
                app.startCollectionWave()
            }
        } label: {
            VStack(spacing: 0) {
                Text("Моя волна по коллекции")
                    .font(.subheadline.weight(.semibold))
                    .opacity(0.78)
                HStack(spacing: 7) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: titleSize * 0.72, weight: .black))
                    Text("Моё")
                        .font(.system(size: titleSize, weight: .heavy))
                        .tracking(-0.5)
                }
            }
            .foregroundStyle(CollectionPalette.ink)
            .frame(maxWidth: .infinity)
            .frame(minHeight: height)
            .background {
                ZStack {
                    CollectionPalette.goldFill
                    WaveField(live: playing, visible: isVisible)
                        .blendMode(.screen)
                        .opacity(0.9)
                }
                .compositingGroup()
            }
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .onAppear { shown = true }
        .onDisappear { shown = false }
        .onScrollVisibilityChange(threshold: 0.02) { inScroll = $0 }
        .accessibilityLabel(spokenLabel(on: on, playing: playing))
        .accessibilityHint("Только скачанное: лайки через один с остальными треками")
    }

    private func spokenLabel(on: Bool, playing: Bool) -> String {
        guard on else { return "Слушать «Мою волну по коллекции»" }
        return playing ? "Пауза: «Моя волна по коллекции»" : "Продолжить «Мою волну по коллекции»"
    }

    /// Поле рисуется, только пока кнопку видно: «Моё», в прокрутке, ничего поверх, приложение активно.
    private var isVisible: Bool {
        shown && inScroll && scenePhase == .active && app.navigation.tab == .mine && !app.navigation.showsNowPlaying && !app.eq.showsScreen
    }
}

// MARK: - «Мне нравится»

struct LikedSection: View {
    @Environment(AppModel.self) private var app
    /// Сколько лайков в колонках (остальное — «Мне нравится ›»).
    static let shelfLimit = 30

    var body: some View {
        let liked = app.lists.shelf.liked
        VStack(alignment: .leading, spacing: CollectionLayout.headerGap) {
            Button {
                app.openMine(.liked)
            } label: {
                CollectionHeader(title: "Мне нравится",
                                 subtitle: liked.isEmpty ? "Ставь ♥ — треки соберутся здесь"
                                     : CollectionText.tracks(liked.count)) {
                    GoldHeart(size: 62)
                        .frame(width: 68, height: 64)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Открыть «Мне нравится»")
            if !liked.isEmpty {
                PagedRows(items: Array(liked.prefix(Self.shelfLimit))) { item in
                    switch item.content {
                    case .saved(let track):
                        TrackRow(track: track) {
                            let saved = app.lists.shelf.liked.compactMap(\.savedTrack)
                            if let index = saved.firstIndex(where: { $0.id == track.id }) {
                                app.playLiked(saved, startAt: index)
                            }
                        }
                    case .pending(let pending):
                        PendingRow(pending: pending)
                    }
                }
            }
        }
    }
}

// MARK: - «Мой <год>»

/// «Итоги» года: плашка года, сколько музыки, топ треков года колонками. Мало данных — честная строка без колонок.
struct YearSection: View {
    let period: StatsPeriod
    @Environment(AppModel.self) private var app

    var body: some View {
        let stats = app.stats
        let report = stats.cachedReport(period)
        let year = period.start.map { stats.calendar.component(.year, from: $0) } ?? 0
        let items = report.map { $0.isEmpty ? [] : app.topItems($0.topTracks) } ?? []
        VStack(alignment: .leading, spacing: CollectionLayout.headerGap) {
            NavigationLink {
                StatsScreen(period: period)
            } label: {
                CollectionHeader(title: "Мой \(year)", subtitle: subtitle(report)) {
                    YearBadge(year: year, size: 60)
                        .frame(width: 68, height: 64)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Открыть итоги года")
            if !items.isEmpty {
                PagedRows(items: items) { item in
                    row(item, in: items)
                }
            }
        }
    }

    private func subtitle(_ report: StatsReport?) -> String {
        guard let report else { return app.stats.loadError ?? "Считаю итоги…" }
        return report.isEmpty ? "Пока мало прослушиваний — послушай ещё" : CollectionText.yearLine(report)
    }

    @ViewBuilder private func row(_ item: CollectionTopItem, in items: [CollectionTopItem]) -> some View {
        let index = items.firstIndex(of: item) ?? 0
        switch item {
        case .track(let track, _):
            TrackRow(track: track) { app.playTop(items, startAt: index) }
        case .stream(let candidate, let rank):
            let player = app.player
            TrackListRow(leading: .artwork(rank.artwork), title: candidate.title,
                         subtitle: (candidate.artist ?? "Неизвестный исполнитель") + " · поток",
                         playback: TrackRowPlayback(current: player.nowPlaying?.id == candidate.id,
                                                    isPlaying: player.isPlaying),
                         action: { app.playTop(items, startAt: index) }) {
                EmptyView()
            } trailing: {
                RowMenuButton { CandidateMenuItems(candidate: candidate) }
            }
            .contextMenu { CandidateMenuItems(candidate: candidate) }
            .accessibilityHint("Играть")
        }
    }
}

// MARK: - «Любимые исполнители»

/// Исполнители года по прослушиваниям: крупные круги, место (у первого — корона), движение против прошлого года
/// (только если в прошлом году что-то слушал), имя и сколько слушал. Тап — страница исполнителя.
struct FavoriteArtistsSection: View {
    let period: StatsPeriod
    @Environment(AppModel.self) private var app
    @ScaledMetric(relativeTo: .title) private var circle: CGFloat = 164

    var body: some View {
        let stats = app.stats
        if let report = stats.cachedReport(period), !report.topArtists.isEmpty {
            let previous = period.previous(calendar: stats.calendar).flatMap { stats.cachedReport($0) }
            let artistsByID = Dictionary(app.artists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            VStack(alignment: .leading, spacing: CollectionLayout.headerGap + 6) {
                NavigationLink {
                    FavoriteArtistsScreen(period: period)
                } label: {
                    CollectionHeader(title: "Любимые исполнители")
                }
                .buttonStyle(.plain)
                .accessibilityHint("Все исполнители года")
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 22) {
                        ForEach(report.topArtists) { rank in
                            Button {
                                app.openArtist(FavoriteArtists.target(rank, byID: artistsByID))
                            } label: {
                                FavoriteArtistCard(rank: rank, trend: ArtistTrend.of(rank, previous: previous?.topArtists),
                                                   artwork: FavoriteArtists.artwork(rank, byID: artistsByID),
                                                   size: circle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, CollectionLayout.inset)
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
            }
            .padding(.top, CollectionLayout.sectionGap)
        }
    }
}

/// Исполнитель из «Итогов» → библиотека: обложка и страница.
enum FavoriteArtists {
    /// Исполнитель библиотеки с тем же именем (или первым из «A, B»).
    static func libraryArtist(_ rank: StatsRank, byID: [String: LibraryArtist]) -> LibraryArtist? {
        let names = [rank.title] + ArtistCredit.split(rank.title).prefix(1)
        for name in names {
            let key = LibrarySearch.normalized(name)
            if let artist = byID[key] { return artist }
        }
        return nil
    }

    static func libraryArtist(_ rank: StatsRank, library: [LibraryArtist]) -> LibraryArtist? {
        let names = [rank.title] + ArtistCredit.split(rank.title).prefix(1)
        for name in names {
            let key = LibrarySearch.normalized(name)
            if let artist = library.first(where: { $0.id == key }) { return artist }
        }
        return nil
    }

    /// Обложка круга: обложка исполнителя библиотеки, иначе — его самого слушаемого трека; нет — nil (инициалы).
    static func artwork(_ rank: StatsRank, byID: [String: LibraryArtist]) -> Artwork? {
        libraryArtist(rank, byID: byID)?.coverSHA256.map { .library(sha256: $0) } ?? rank.artwork
    }

    static func artwork(_ rank: StatsRank, library: [LibraryArtist]) -> Artwork? {
        libraryArtist(rank, library: library)?.coverSHA256.map { .library(sha256: $0) } ?? rank.artwork
    }

    static func target(_ rank: StatsRank, byID: [String: LibraryArtist]) -> ArtistModel.Target {
        if let artist = libraryArtist(rank, byID: byID) { return ArtistModel.Target(artist.credit) }
        return .name(ArtistCredit.split(rank.title).first ?? rank.title)
    }

    static func target(_ rank: StatsRank, library: [LibraryArtist]) -> ArtistModel.Target {
        if let artist = libraryArtist(rank, library: library) { return ArtistModel.Target(artist.credit) }
        return .name(ArtistCredit.split(rank.title).first ?? rank.title)
    }
}

/// Круг, место с короной и движением, имя, время.
struct FavoriteArtistCard: View {
    let rank: StatsRank
    let trend: ArtistTrend?
    let artwork: Artwork?
    let size: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let artwork {
                    ArtworkSquare(artwork: artwork, variant: .medium, cornerRadius: 0)
                } else {
                    InitialsCircle(name: rank.title)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.06), lineWidth: 0.5))
            HStack(spacing: 7) {
                Text("\(rank.rank)")
                    .font(.headline)
                    .monospacedDigit()
                if rank.rank == 1 {
                    Image(systemName: "crown.fill")
                        .font(.subheadline)
                        .foregroundStyle(CollectionPalette.gold)
                }
                if let trend {
                    TrendMark(trend: trend)
                }
            }
            .padding(.top, 12)
            Text(rank.title)
                .font(.body.weight(.medium))
                .lineLimit(1)
                .padding(.top, 4)
            Text(CollectionText.listeningTime(rank.seconds))
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
        }
        .frame(width: size)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(rank.rank) место, \(rank.title), \(CollectionText.listeningTime(rank.seconds))"
                            + (trend.map { ", " + TrendMark.spoken($0) } ?? ""))
        .accessibilityHint("Открыть страницу исполнителя")
    }
}

/// ▲ выше, ▼ ниже, «—» на том же месте.
struct TrendMark: View {
    let trend: ArtistTrend

    var body: some View {
        switch trend {
        case .up:
            Image(systemName: "arrowtriangle.up.fill").font(.caption).foregroundStyle(Color(red: 0.2, green: 0.82, blue: 0.4))
        case .down:
            Image(systemName: "arrowtriangle.down.fill").font(.caption).foregroundStyle(Color(red: 1, green: 0.32, blue: 0.27))
        case .same:
            Image(systemName: "minus").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    static func spoken(_ trend: ArtistTrend) -> String {
        switch trend {
        case .up: "выше, чем в прошлом году"
        case .down: "ниже, чем в прошлом году"
        case .same: "на том же месте"
        }
    }
}

// MARK: - «Ещё у вас в коллекции»

/// Плитки в две колонки: только то, что есть, у каждой — настоящая подпись. Пустое не показывается («Плейлисты» —
/// всегда: там создаётся первый).
struct MoreInCollection: View {
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    private let columns = [GridItem(.flexible(), spacing: 12, alignment: .top),
                           GridItem(.flexible(), spacing: 12, alignment: .top)]

    var body: some View {
        VStack(alignment: .leading, spacing: CollectionLayout.headerGap + 8) {
            CollectionHeader(title: "Ещё у вас в коллекции", chevron: false)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                playlists
                albums
                artists
                tracks
                podcasts
                recognized
                recent
                downloads
                mashups
            }
            .padding(.horizontal, CollectionLayout.inset)
        }
    }

    @ViewBuilder private var playlists: some View {
        let latest = app.lists.shelf.playlists.first
        CollectionTile(title: "Плейлисты", subtitle: latest?.name ?? "Создать первый",
                       hint: "Открыть плейлисты", action: { app.openMine(.playlists) }) {
            if let latest {
                CollageView(covers: Collage.covers(latest.items), custom: app.lists.customArtwork(latest.id),
                            cornerRadius: 8)
            } else {
                TileIcon(systemImage: "music.note.list")
            }
        }
    }

    @ViewBuilder private var albums: some View {
        // Случайный альбом дня (один на местные сутки), а не последний.
        if let pick = DailyPick.pick(app.albums, tile: .albums) {
            CollectionTile(title: "Альбомы", subtitle: pick.title, hint: "Открыть альбомы",
                           action: { app.openMine(.albums) }) {
                ArtworkSquare(artwork: pick.coverSHA256.map { .library(sha256: $0) }, cornerRadius: 8)
            }
        }
    }

    @ViewBuilder private var artists: some View {
        let followed = app.follows.followed.count
        if !app.artists.isEmpty || followed > 0 {
            // Случайный исполнитель дня (один на местные сутки); подписки — числом после него.
            let artist = DailyPick.pick(app.artists, tile: .artists)
            let name = artist?.name
            let subtitle = name.map { $0 + (followed > 0 ? " · следите: \(followed)" : "") } ?? "Вы следите: \(followed)"
            CollectionTile(title: "Исполнители", subtitle: subtitle, hint: "Открыть исполнителей",
                           action: { app.openMine(.artists) }) {
                Group {
                    if let cover = artist?.coverSHA256 {
                        ArtworkSquare(artwork: .library(sha256: cover), cornerRadius: 0)
                    } else {
                        InitialsCircle(name: artist?.name ?? "♪")
                    }
                }
                .clipShape(Circle())
            }
        }
    }

    @ViewBuilder private var tracks: some View {
        if !app.tracks.isEmpty {
            // Обложка — случайного трека дня, а не самого нового.
            let pick = DailyPick.pick(app.tracks, tile: .tracks)
            CollectionTile(title: "Треки", subtitle: CollectionText.tracks(app.tracks.count),
                           hint: "Открыть все треки", action: { app.openMine(.tracks) }) {
                ArtworkSquare(artwork: pick?.coverSHA256.map { .library(sha256: $0) }, cornerRadius: 8)
            }
        }
    }

    @ViewBuilder private var podcasts: some View {
        if let latest = app.podcasts.first {
            NavigationLink {
                PodcastsScreen()
            } label: {
                CollectionTile(title: "Подкасты", subtitle: latest.artistName ?? latest.title,
                               hint: "Открыть подкасты", action: nil) {
                    ArtworkSquare(artwork: latest.coverSHA256.map { .library(sha256: $0) }, cornerRadius: 8)
                }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var recognized: some View {
        let shazam = app.shazam
        if let latest = shazam.history.first {
            CollectionTile(title: "Распознанное", subtitle: latest.title,
                           hint: "Открыть распознанное", action: { shazam.showsHistory = true }) {
                if let url = latest.coverURL {
                    ArtworkSquare(artwork: .remote(url), cornerRadius: 8)
                } else {
                    TileIcon(systemImage: "waveform.badge.magnifyingglass")
                }
            }
        }
    }

    @ViewBuilder private var recent: some View {
        if let latest = MineModel.recent(albums: app.albums, tracks: app.tracks, limit: 1).first {
            NavigationLink {
                RecentlyAddedScreen()
            } label: {
                CollectionTile(title: "Недавние", subtitle: latest.title,
                               hint: "Открыть недавно добавленные", action: nil) {
                    ArtworkSquare(artwork: latest.artwork, cornerRadius: 8)
                }
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private var downloads: some View {
        let active = app.board.active
        if let first = active.first {
            CollectionTile(title: "Загрузки", subtitle: "Качается: \(active.count) · \(first.title)",
                           hint: "Открыть загрузки", action: { app.openMine(.tracks) }) {
                TileIcon(systemImage: "arrow.down.circle")
            }
        }
    }

    @ViewBuilder private var mashups: some View {
        if settings[.experimentsEnabled] {
            let count = app.mashups.projects.count
            NavigationLink {
                MashupsListView()
            } label: {
                CollectionTile(title: "Миксапы", subtitle: count > 0 ? CollectionText.projects(count) : "Эксперимент",
                               hint: "Открыть миксапы", action: nil) {
                    TileIcon(systemImage: "waveform.path")
                }
            }
            .buttonStyle(.plain)
            .task { app.mashups.observe() }
        }
    }
}

/// Плитка: квадрат 60 слева, название (в одну строку, ужимается) и серая подпись (до двух строк). action nil — плитка внутри NavigationLink.
struct CollectionTile<Thumb: View>: View {
    let title: String
    let subtitle: String
    let hint: String
    let action: (() -> Void)?
    @ViewBuilder var thumb: Thumb
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 60

    var body: some View {
        if let action {
            Button(action: action) { content }
                .buttonStyle(.plain)
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 11) {
            thumb
                .frame(width: side, height: side)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(hint)
    }
}

/// Квадрат плитки без обложки: тёмная подложка и золотой значок.
struct TileIcon: View {
    let systemImage: String

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(white: 0.11))
            .overlay {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(CollectionPalette.gold)
            }
            .accessibilityHidden(true)
    }
}

extension RecentItem {
    var title: String {
        switch self {
        case .album(let album): album.title
        case .track(let track): track.title
        }
    }

    var artwork: Artwork? {
        switch self {
        case .album(let album): album.coverSHA256.map { .library(sha256: $0) }
        case .track(let track): track.coverSHA256.map { .library(sha256: $0) }
        }
    }
}
