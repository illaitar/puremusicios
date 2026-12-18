import SwiftUI
import Core
import Equalizer
import Library
import Player
import Presentation
import Settings
import Sourcing

/// Верх «Сейчас играет»: ⌄ (свернуть), капсула станции радио («радио · по «…»», «Моя волна»), «⋯».
struct NowPlayingTopBar: View {
    let info: NowPlayingInfo?
    let track: LibraryTrack?
    var layout = PlayerScreenLayout.standard
    @Environment(AppModel.self) private var app
    @Environment(\.coverScene) private var scene

    var body: some View {
        HStack(spacing: 12) {
            Button {
                app.navigation.showsNowPlaying = false
            } label: {
                SceneCircle(systemImage: "chevron.down")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Свернуть")
            Spacer(minLength: 0)
            if layout.shows(.radioCapsule), let seed = app.radio.seed {
                Text(seed.badge)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(Color(scene.text))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color(scene.surface), in: Capsule())
                    .accessibilityLabel(seed.title)
            }
            Spacer(minLength: 0)
            if layout.shows(.moreMenu) {
                NowPlayingMoreMenu(info: info, track: track)
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
    }
}

/// Круглая кнопка сцены: 44, плашка в цвет обложки, светлый знак.
struct SceneCircle: View {
    let systemImage: String
    @Environment(\.coverScene) private var scene

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Color(scene.text))
            .frame(width: 44, height: 44)
            .background(Color(scene.surface), in: Circle())
            .contentShape(Circle())
    }
}

/// «⋯»: у трека библиотеки — общее меню трека («Информация», альбом, исполнитель, удалить с подтверждением);
/// у потока — его альбом и исполнитель; и всегда — «Эквалайзер: <профиль>»; станция радио — её название и
/// «Выключить радио» (план 14).
struct NowPlayingMoreMenu: View {
    let info: NowPlayingInfo?
    let track: LibraryTrack?
    @Environment(AppModel.self) private var app

    var body: some View {
        let album = info?.album.flatMap { $0.isEmpty ? nil : $0 }
        let artist = info?.artist.flatMap { $0.isEmpty ? nil : $0 }
        let source = info.flatMap { app.sourceLine(for: $0, track: app.player.current) }
        Menu {
            if let source { Text(source) }
            EQProfileMenu()
            if case .station(let title) = app.radio.mode {
                Section(title) {
                    Button {
                        app.stopRadio()
                    } label: {
                        Label("Выключить радио", systemImage: "stop.circle")
                    }
                }
            }
            if let track {
                TrackMenuItems(track: track, queues: false)
            } else {
                if let candidate = app.playingStreamCandidate {
                    RadioMenuItem(seed: .candidate(candidate))
                    LikeMenuItem(target: .candidate(candidate))
                    AddToPlaylistMenuItem(target: .candidate(candidate), title: candidate.title)
                    // План 28: поток — ссылка и карточка (файла у несохранённого нет).
                    ShareMenuItem(stream: candidate, artwork: info.flatMap { Artwork($0.artwork) })
                }
                if let album {
                    Button {
                        // browseID знает поток из строки поиска.
                        app.showAlbum(artist: artist, title: album,
                                      browseID: app.playingStreamCandidate?.albumBrowseID)
                    } label: {
                        Label("Альбом «\(album)»", systemImage: "square.stack")
                    }
                }
                // Исполнители строки, из которой включён поток (куски со ссылками); без строки — делится имя.
                ArtistMenuItems(artist: artist, credits: app.playingStreamCandidate?.artists ?? [])
            }
        } label: {
            SceneCircle(systemImage: "ellipsis")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ещё")
    }
}

/// Прогресс: дорожка 5 pt (тянется пальцем), под ней — прошло, качество файла или «Поток», вся длина.
struct NowPlayingProgress: View {
    let info: NowPlayingInfo
    let track: LibraryTrack?
    /// Подпись качества посередине («Opus 128 · 3,4 МБ», «Поток · не сохранён»); метка «радио» — всегда.
    var showsQuality = true
    @Environment(AppModel.self) private var app
    @Environment(\.coverScene) private var scene
    @State private var scrub: Double?

    var body: some View {
        let player = app.player
        let duration = info.durationSeconds ?? track.map { Double($0.durationMs) / 1000 }
        let shown = scrub ?? player.elapsedSeconds
        VStack(spacing: 8) {
            ScrubBar(position: shown, total: duration, scrub: $scrub) { target in
                Task {
                    await player.seek(to: target)
                    scrub = nil
                }
            }
            HStack(spacing: 8) {
                Text(Formatting.duration(Int(duration.map { min(shown, $0) } ?? shown)))
                    .frame(minWidth: 44, alignment: .leading)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    // Элемент поставлен радио (станция или «Продолжать похожим»).
                    if app.isRadio(player.currentEntry) { RadioBadge() }
                    if showsQuality {
                        if let track, !info.isStream {
                            Text(Formatting.quality(codec: track.codec, kbps: track.kbps, sizeBytes: track.sizeBytes))
                        } else {
                            Text("Поток · не сохранён")
                        }
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Text(duration.map { Formatting.duration(Int($0)) } ?? "")
                    .frame(minWidth: 44, alignment: .trailing)
            }
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(Color(scene.muted))
        }
    }
}

/// Дорожка прогресса: заливка белым, тянется по всей ширине; длина неизвестна (поток ещё собирается) — без перемотки.
struct ScrubBar: View {
    let position: Double
    let total: Double?
    @Binding var scrub: Double?
    let seek: (Double) -> Void
    @Environment(\.coverScene) private var scene

    var body: some View {
        let length = max(total ?? 0, 0)
        let fraction = length > 0 ? min(max(position / length, 0), 1) : 0
        let dragging = scrub != nil
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color(scene.track))
                Capsule().fill(.white).frame(width: width * fraction)
            }
            .frame(height: dragging ? 9 : 5)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard length > 0, width > 0 else { return }
                        scrub = min(max(value.location.x / width, 0), 1) * length
                    }
                    .onEnded { _ in
                        guard let target = scrub else { return }
                        seek(target)
                    },
                isEnabled: length > 0
            )
        }
        .frame(height: 24)
        .animation(.easeOut(duration: 0.15), value: dragging)
        .accessibilityElement()
        .accessibilityLabel("Позиция")
        .accessibilityValue(length > 0
            ? "\(Formatting.duration(Int(position))) из \(Formatting.duration(Int(length)))"
            : Formatting.duration(Int(position)))
        .accessibilityAdjustableAction { direction in
            guard length > 0 else { return }
            let step = direction == .increment ? 10.0 : -10.0
            seek(min(max(position + step, 0), length))
        }
    }
}

/// Назад, большая белая «Играть/Пауза» (поток прослушки собирается или ждёт байт — крутилка), вперёд.
struct NowPlayingTransport: View {
    let disabled: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.coverScene) private var scene

    var body: some View {
        let player = app.player
        let preparing = app.listening.pending != nil
        // План 19: поток на своём движке ждёт байт — крутилка, но кнопка жива: нажатие — пауза.
        let buffering = player.isBuffering && player.isPlaying
        HStack {
            Spacer()
            Button {
                Task { await player.previous() }
            } label: {
                Image(systemName: "backward.fill").font(.system(size: 34))
                    .frame(width: 64, height: 64)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Предыдущий")
            Spacer()
            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle().fill(.white)
                    if preparing || buffering {
                        ProgressView().tint(Color(scene.background)).controlSize(.large)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 34))
                            .foregroundStyle(Color(scene.background))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 84, height: 84)
            }
            .disabled(preparing)
            .accessibilityLabel(preparing ? "Поток собирается" : (player.isPlaying ? "Пауза" : "Играть"))
            .accessibilityValue(buffering ? "Буферизация" : "")
            Spacer()
            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill").font(.system(size: 34))
                    .frame(width: 64, height: 64)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Следующий")
            Spacer()
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

/// Нижние плитки по раскладке (план 11): «Текст», «Очередь», «Эквалайзер» (долгое нажатие — включить или выключить,
/// «Громче»), «Радио», «Перемешать», «Повтор», «Вывод».
struct NowPlayingTiles: View {
    var tiles: [PlayerTile] = PlayerScreenLayout.standard.visibleTiles
    let lyricsAvailable: Bool
    @Binding var showsQueue: Bool
    @Environment(AppModel.self) private var app
    @Environment(EQController.self) private var eq
    @State private var showsHearingNote = false

    var body: some View {
        HStack(spacing: 10) {
            ForEach(tiles) { tile in
                self.tile(tile)
            }
        }
        .louderHearingNote(isPresented: $showsHearingNote)
    }

    @ViewBuilder
    private func tile(_ tile: PlayerTile) -> some View {
        let player = app.player
        switch tile {
        case .lyrics:
            let lyrics = app.lyrics
            SceneTile(title: tile.title, systemImage: lyrics.isShown ? "quote.bubble.fill" : "quote.bubble",
                      isOn: lyrics.isShown) {
                lyrics.isShown.toggle()
            }
            .disabled(!lyricsAvailable && !lyrics.isShown)
            .accessibilityLabel(lyrics.isShown ? "Скрыть текст" : "Текст")
        case .queue:
            SceneTile(title: tile.title, systemImage: tile.systemImage, isOn: false) {
                showsQueue = true
            }
        case .equalizer:
            SceneTile(title: tile.title, systemImage: tile.systemImage, isOn: eq.wantsTap) {
                eq.showsScreen = true
            }
            .contextMenu {
                Button {
                    eq.setEnabled(!eq.isEnabled)
                } label: {
                    Label(eq.isEnabled ? "Выключить эквалайзер" : "Включить эквалайзер",
                          systemImage: eq.isEnabled ? "slider.vertical.3" : "power")
                }
                Toggle(isOn: Binding(get: { eq.louder.on }, set: { if eq.setLouder($0) { showsHearingNote = true } })) {
                    Label("Громче", systemImage: "speaker.wave.3")
                }
                .disabled(!eq.isEnabled)
            }
        case .radio:
            let radioOn = app.radio.seed != nil
            let radioStart = radioStarter
            SceneTile(title: tile.title, systemImage: tile.systemImage, isOn: radioOn,
                      busy: app.radio.starting != nil) {
                if radioOn {
                    app.stopRadio()
                } else {
                    radioStart?()
                }
            }
            .disabled(app.radio.starting != nil || (!radioOn && radioStart == nil))
            .accessibilityLabel(radioOn ? "Выключить радио" : "Радио по этому треку")
        case .shuffle:
            SceneTile(title: tile.title, systemImage: tile.systemImage, isOn: player.isShuffled) {
                player.setShuffle(!player.isShuffled)
            }
            // У одиночного потока прослушки перемешивать нечего (как в листе «Очередь»).
            .disabled(player.nowPlaying?.isStream == true && player.queue.isEmpty)
            .accessibilityLabel(player.isShuffled ? "Перемешано" : "Перемешать")
        case .repeatMode:
            let mode = player.repeatMode
            SceneTile(title: mode == .one ? "Один" : tile.title, systemImage: mode == .one ? "repeat.1" : "repeat",
                      isOn: mode != .off) {
                player.setRepeat(mode.next)
            }
            .accessibilityLabel(mode.accessibilityTitle)
        case .output:
            OutputTile(title: tile.title, systemImage: tile.systemImage)
        }
    }

    /// Радио от того, что играет: трек библиотеки или поток, включённый из строки; иначе — не от чего.
    private var radioStarter: (() -> Void)? {
        let player = app.player
        guard let info = player.nowPlaying else { return nil }
        if !info.isStream, let track = player.current {
            return { app.startRadio(track: track) }
        }
        guard let candidate = app.playingStreamCandidate else { return nil }
        return { app.startRadio(candidate: candidate) }
    }
}

/// Плитка 56 pt: знак и подпись 11 pt; включённая — светлая.
struct SceneTile: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    var busy = false
    let action: () -> Void
    @Environment(\.coverScene) private var scene
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                if busy {
                    ProgressView().tint(Color(isOn ? scene.background : scene.text)).frame(height: 22)
                } else {
                    Image(systemName: systemImage).font(.system(size: 18, weight: .medium)).frame(height: 22)
                }
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(Color(isOn ? scene.background : scene.text))
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(Color(isOn ? scene.text : scene.surface),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
