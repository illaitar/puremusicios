import SwiftUI
import Core
import Equalizer
import Library
import Player
import Presentation
import Settings
import Sourcing

/// «Сейчас играет», редизайн A «Сцена обложки»: весь экран — тёмный оттенок доминирующего цвета обложки
/// (`CoverCache.scene`), сверху ⌄, капсула радио и «⋯», большая обложка (или «Текст»), название с ♥, исполнитель-ссылка,
/// прогресс с подписью качества, большая белая кнопка, снизу плитки «Текст», «Очередь», «Эквалайзер», «Радио».
/// Ряды, плитки и мелочи — по раскладке из «Настройки → Плеер» (план 11, `PlayerScreenLayout`); по умолчанию — ровно
/// экран A. «⌄» и строки ошибок всегда на месте.
struct NowPlayingView: View {
    @Environment(AppModel.self) private var app
    @Environment(EQController.self) private var eq
    @Environment(SettingsStore.self) private var settings
    @State private var showsQueue = false

    var body: some View {
        @Bindable var eq = eq
        let player = app.player
        let info = player.nowPlaying
        let track = info?.isStream == false ? player.current : nil
        let lyricsItem = LyricsItem(info, track: player.current)
        let artwork = info.flatMap { Artwork($0.artwork) }
        let scene = app.covers.scene(artwork)
        let layout = settings[.playerLayout]
        let showsLyrics = app.lyrics.isShown && lyricsItem != nil
        // Текст песни встаёт на место обложки, даже если сама обложка выключена.
        let rows = layout.rows.filter { $0.isOn || ($0.element == .cover && showsLyrics) }.map(\.element)
        VStack(spacing: 0) {
            NowPlayingTopBar(info: info, track: track, layout: layout)
                .padding(.bottom, 18)
            if !rows.contains(.title) {
                NowPlayingMessages(info: info)
            }
            ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                let isLast = index == rows.count - 1
                // Последний ряд (если это не обложка) прижат книзу; без обложки остальные стоят сверху.
                if isLast, row != .cover {
                    Spacer(minLength: 16)
                        .layoutPriority(-2)
                }
                rowView(row, info: info, track: track, artwork: artwork, lyricsItem: lyricsItem, layout: layout)
                    .padding(.top, index == 0 || (isLast && row != .cover) ? 0 : row.gap)
            }
        }
        .padding(.bottom, 12)
        .padding(.horizontal, 24)
        .padding(.top, 16)
        .foregroundStyle(.white)
        .environment(\.coverScene, scene)
        .background { Color(scene.background).ignoresSafeArea() }
        .animation(.easeInOut(duration: 0.5), value: scene)
        .presentationBackground(Color(scene.background))
        .presentationDragIndicator(.hidden)
        .task(id: artwork) {
            guard let artwork else { return }
            await app.covers.loadTint(artwork)
        }
        .sheet(isPresented: $eq.showsScreen) { NavigationStack { EQScreen() } }
        .sheet(isPresented: $showsQueue) { QueueSheet() }
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                EQToastView()
                ListsErrorToast()
                NoticeToastView()      // «Радио по «…»» и причина, если не включилось (план 14): лист закрывает корневой тост
            }
        }
        .trackMenu()
        // Удалили единственный трек — играть нечего, показывать тоже.
        .onChange(of: info == nil) { _, isEmpty in
            if isEmpty { app.navigation.showsNowPlaying = false }
        }
        // Ошибку удаления видели здесь — со шторкой она уходит, а не висит до следующего удаления.
        .onDisappear { app.clearDeleteError() }
    }
}

extension NowPlayingView {
    /// Ряд раскладки. Строки ошибок идут сразу под названием (или под верхом, если названия нет).
    @ViewBuilder
    private func rowView(_ row: PlayerRow, info: NowPlayingInfo?, track: LibraryTrack?, artwork: Artwork?,
                         lyricsItem: LyricsItem?, layout: PlayerScreenLayout) -> some View {
        switch row {
        case .cover:
            Group {
                if app.lyrics.isShown, let lyricsItem {
                    LyricsPanel(item: lyricsItem)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    NowPlayingCover(artwork: artwork, trackID: track?.id)
                }
            }
            .layoutPriority(-1)
        case .title:
            VStack(spacing: 0) {
                NowPlayingTitle(info: info, track: track, layout: layout)
                NowPlayingMessages(info: info)
            }
        case .progress:
            if let info {
                NowPlayingProgress(info: info, track: track, showsQuality: layout.shows(.quality))
            }
        case .transport:
            if track?.isPodcast == true {
                PodcastTransport(disabled: info == nil)     // план 26: −15 с, +30 с, скорость
            } else {
                NowPlayingTransport(disabled: info == nil)
            }
        case .volume:
            NowPlayingVolume()
        case .tiles:
            NowPlayingTiles(tiles: layout.visibleTiles, lyricsAvailable: lyricsItem != nil, showsQueue: $showsQueue)
        }
    }
}

extension PlayerRow {
    /// Отступ сверху, когда ряд не первый (числа экрана A: название 26, перемотка 22, кнопки 20).
    var gap: CGFloat {
        switch self {
        case .cover: 22
        case .title: 26
        case .progress: 22
        case .transport: 20
        case .volume: 18
        case .tiles: 20
        }
    }
}

extension EnvironmentValues {
    /// Цвета «Сцены обложки» для элементов «Сейчас играет».
    @Entry var coverScene: CoverPalette.Scene = CoverPalette.scene(CoverPalette.fallback)
}

/// Большая обложка со скруглением 22: квадрат по ширине, на невысоком экране — меньше. «Живая обложка» (план 11) —
/// на самом квадрате; trackID — трек библиотеки (доли из его анализа), у потока nil.
struct NowPlayingCover: View {
    let artwork: Artwork?
    var trackID: String?
    @Environment(AppModel.self) private var app
    @Environment(\.coverScene) private var scene

    var body: some View {
        let image = artwork.flatMap { app.covers.image($0, variant: .full) ?? app.covers.image($0, variant: .thumbnail) }
        Color.white.opacity(0.08)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.system(size: 64)).foregroundStyle(.white.opacity(0.5))
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
            .liveCover(tint: Color(scene.heroRing), trackID: trackID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
            .task(id: CoverRequest(artwork: artwork,
                                   evictions: artwork.map { app.covers.evictions($0, variant: .full) } ?? 0)) {
                guard let artwork else { return }
                await app.covers.load(artwork, variant: .full)
            }
    }
}

/// Название (24, жирное) с ♥ справа, под ним исполнитель — ссылка с точечным подчёркиванием. У потока ещё ⤓.
struct NowPlayingTitle: View {
    let info: NowPlayingInfo?
    let track: LibraryTrack?
    var layout = PlayerScreenLayout.standard
    @Environment(AppModel.self) private var app
    @Environment(\.coverScene) private var scene

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Text(info?.title ?? "Ничего не играет")
                    .font(.title2.bold())
                    .lineLimit(1)
                ArtistLink(artist: info?.artist.flatMap { $0.isEmpty ? nil : $0 },
                           credits: (track?.artists ?? app.playingStreamCandidate?.artists) ?? [],
                           tint: Color(scene.text))
                    .font(.body)
            }
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 4) {
                if layout.shows(.saveStream), let candidate = app.playingStreamCandidate {
                    SaveControl(candidate: candidate)
                }
                if layout.shows(.like), let target = likeTarget {
                    LikeButton(target: target)
                }
            }
        }
    }

    /// Чему ставится ♥: трек библиотеки — по id, поток — по строке, из которой он включён; иначе — нечему.
    private var likeTarget: ListTarget? {
        guard let info else { return nil }
        if let track { return .track(track.id) }
        guard info.isStream else { return nil }
        return app.playingStreamCandidate.map { .candidate($0) }
    }
}

/// Честные строки под названием: сбой воспроизведения, радио, удаление, сохранение потока.
struct NowPlayingMessages: View {
    let info: NowPlayingInfo?
    @Environment(AppModel.self) private var app
    @State private var dismissedErrors: Set<String> = []

    var body: some View {
        let errors = [app.player.failure?.caption(for: info?.id), app.radio.failure, app.deleteError]
            .compactMap { $0 }
        let visibleErrors = errors.filter { !dismissedErrors.contains($0) }
        let stream = app.playingStreamCandidate
        let saveSpeaks = stream.map { SaveCaption.speaks(app.board.entry(for: $0.id).status) } ?? false
        // План 19: поток ждёт байт — мягкая пауза, играть продолжит сам (крутилка — на большой кнопке).
        let buffering = app.player.isBuffering
        VStack(alignment: .leading, spacing: 2) {
            if !visibleErrors.isEmpty || saveSpeaks || buffering {
                if buffering {
                    Text("Буферизация…").foregroundStyle(.white.opacity(0.7))
                }
                ForEach(visibleErrors, id: \.self) { text in
                    HStack(spacing: 4) {
                        Text(text)
                            .foregroundStyle(Color(red: 1, green: 0.62, blue: 0.56))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            dismissedErrors.insert(text)
                        } label: {
                            Image(systemName: "xmark")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Закрыть уведомление")
                    }
                }
                if let stream, saveSpeaks {
                    SaveCaption(candidate: stream)
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, visibleErrors.isEmpty && !saveSpeaks && !buffering ? 0 : 8)
        .onChange(of: errors) { _, current in
            dismissedErrors.formIntersection(current)
        }
    }
}
