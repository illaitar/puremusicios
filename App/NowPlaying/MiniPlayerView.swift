import SwiftUI
import Player
import Presentation

/// Мини-плеер над вкладками: трек библиотеки или поток. Обложка 40, название и исполнитель, ♥ (красное, если
/// нравится), большая пауза. Прошедшее время — заливка карточки слева цветом обложки. Тап — «Сейчас играет»,
/// смахнуть влево — следующий, вправо — предыдущий.
/// Свёрнутая панель вкладок (`.inline`) — узкая строка: обложка, название и пауза.
struct MiniPlayerView: View {
    let onOpen: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        let player = app.player
        let info = player.nowPlaying
        let compact = placement == .inline
        // Пока добывается поток (5–7 с), показываем то, что выбрано, с подписью «Загружаю…».
        let pending = app.listening.pending
        // Поток очереди (тап по «Плейлисту дня», альбому, волне) собирается: трек уже показан, крутится загрузка.
        let loading = pending != nil || player.isLoadingStream
        let artwork = pending.map { $0.thumbnailURL.map { Artwork.remote($0) } } ?? info.flatMap { Artwork($0.artwork) }
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                CoverImage(artwork: artwork, size: compact ? 28 : 40, cornerRadius: compact ? 4 : 6)
                VStack(alignment: .leading, spacing: 0) {
                    Text(pending?.title ?? info?.title ?? "Ничего не играет")
                        .font(compact ? .subheadline.weight(.medium) : TrackRowStyle.titleFont)
                        .lineLimit(1)
                    if !compact {
                        caption(info: info, pending: loading)
                            .font(TrackRowStyle.subtitleFont)
                            .lineLimit(1)
                    }
                }
            }
            // VoiceOver: обложка и подписи — одна кнопка «открыть «Сейчас играет»», как тап по строке.
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(info != nil ? .isButton : [])
            .accessibilityHint(info != nil ? "Открыть «Сейчас играет»" : "")
            .accessibilityAction {
                if info != nil { onOpen() }
            }
            .accessibilityAction(named: "Следующий") {
                if info != nil, pending == nil { player.next() }
            }
            .accessibilityAction(named: "Предыдущий") {
                if info != nil, pending == nil { Task { await player.previous() } }
            }
            Spacer(minLength: 4)
            if !compact, pending == nil, let target = likeTarget(info) {
                MiniLikeButton(target: target)
            }
            if loading {
                ProgressView()
                    .frame(width: 44, height: 44)
            } else {
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 20 : 26))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Пауза" : "Играть")
                .disabled(info == nil)
            }
        }
        .padding(.leading, compact ? 10 : 8)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if info != nil, pending == nil {
                MiniProgressFill(color: Color(app.covers.scene(artwork).surface))
            }
        }
        .clipShape(Capsule())
        .contentShape(Rectangle())
        .onTapGesture {
            if info != nil { onOpen() }
        }
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    guard info != nil, pending == nil, abs(value.translation.width) > abs(value.translation.height),
                          abs(value.translation.width) > 60 else { return }
                    if value.translation.width < 0 {
                        player.next()
                    } else {
                        Task { await player.previous() }
                    }
                }
        )
    }

    /// Под названием: «Загружаю…», «Буферизация…», сбой (красным) или исполнитель.
    @ViewBuilder private func caption(info: NowPlayingInfo?, pending: Bool) -> some View {
        let player = app.player
        if pending {
            Text("Загружаю…").foregroundStyle(.secondary)
        } else if player.isBuffering {
            // План 19: поток ждёт байт — мягкая пауза, играть продолжит сам.
            Text("Буферизация…").foregroundStyle(.secondary)
        } else if let caption = player.failure?.caption(for: info?.id) {
            // Ошибка важнее исполнителя: строка та же, места в аксессуаре на третью нет.
            Text(caption).foregroundStyle(.red)
        } else {
            Text(info?.artist ?? (info == nil ? "Выбери трек в «Моё»" : "")).foregroundStyle(.secondary)
        }
    }

    /// Чему ставится ♥: трек библиотеки — по id, поток — по строке, из которой он включён; иначе — нечему.
    private func likeTarget(_ info: NowPlayingInfo?) -> ListTarget? {
        guard let info else { return nil }
        if let track = app.player.current { return .track(track.id) }
        guard info.isStream else { return nil }
        return app.playingStreamCandidate.map { .candidate($0) }
    }
}

/// ♥ мини-плеера: красное залитое, если нравится; несохранённый поток ещё и скачивается (как ♥ на «Сейчас играет»).
private struct MiniLikeButton: View {
    let target: ListTarget
    @Environment(AppModel.self) private var app

    var body: some View {
        let liked = app.lists.isLiked(target)
        Button {
            let lists = app.lists
            Task { await lists.toggleLike(target) }
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 22))
                .foregroundStyle(liked ? Color.red : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: liked)
        .accessibilityLabel(liked ? "Убрать из «Мне нравится»" : "Мне нравится")
    }
}

/// Прошедшая доля трека — заливка от левого края. Позицию плеер публикует раз в 0,5 с; между тиками заливку ведёт
/// линейная анимация той же длины, а сама заливка — масштаб готового прямоугольника (без пересчёта раскладки).
/// Позицию читает только этот вид: тики плеера не перерисовывают ни карточку, ни списки.
private struct MiniProgressFill: View {
    let color: Color
    @Environment(AppModel.self) private var app

    var body: some View {
        let player = app.player
        let duration = player.nowPlaying?.durationSeconds ?? 0
        let fraction = duration > 0 ? min(max(player.elapsedSeconds / duration, 0), 1) : 0
        Rectangle()
            .fill(color)
            .scaleEffect(x: fraction, y: 1, anchor: .leading)
            .animation(player.isPlaying ? .linear(duration: 0.5) : .easeOut(duration: 0.2), value: fraction)
            .accessibilityHidden(true)
    }
}

extension PlayerError {
    /// Другой трек мог завершиться ошибкой до автоматического перехода по очереди.
    func caption(for currentID: String?) -> String? {
        guard currentID == nil || currentID == trackID else { return nil }
        return message
    }
}
