import SwiftUI
import Core
import Library
import Presentation
import Recognizer

extension View {
    /// Шторка «Скачано с YouTube» над корнем. Открывается, только пока приложение активно и «Сейчас играет» закрыт;
    /// открытая не закрывается сама (смахнуть нельзя — только «Сохранить» или «Оставить как есть»).
    /// Возврат в приложение поднимает треки, оставшиеся на проверке (`RecognitionBoard.resume`).
    func recognitionSheet() -> some View {
        modifier(RecognitionSheetHost())
    }
}

private struct RecognitionSheetHost: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var shown: RecognitionProposal?

    func body(content: Content) -> some View {
        let recognition = app.recognition
        content
            .sheet(item: $shown) { proposal in
                SaveTrackSheet(proposal: proposal)
            }
            .onChange(of: recognition.proposal, initial: true) { sync() }
            .onChange(of: app.navigation.showsNowPlaying) { sync() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                sync()
                guard phase == .active else { return }
                Task { await recognition.resume() }
            }
    }

    /// Шторку открываем при удобном случае, закрываем — только когда предложение ушло (принято или оставлено).
    private func sync() {
        guard let proposal = app.recognition.proposal else {
            shown = nil
            return
        }
        if shown?.id == proposal.id { return }
        if scenePhase == .active && !app.navigation.showsNowPlaying { shown = proposal }
    }
}

/// «Скачано с YouTube» (макет covers.html, карточка 1): распознанные поля с ✓ у уверенных, лента обложек кандидатов,
/// варианты списком. Поля правятся руками. «Сохранить» — выбранное, «Оставить как есть» — поля от TitleCleaner.
struct SaveTrackSheet: View {
    let proposal: RecognitionProposal
    @Environment(AppModel.self) private var app
    @State private var title = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var year = ""
    /// Кандидат, чьи поля в форме (✓ — по нему).
    @State private var picked: MetaCandidate.ID?
    /// Обложка: кандидат или nil — оставить текущую.
    @State private var cover: MetaCandidate.ID?
    @State private var filled = false

    /// Живое предложение: после неудачного «Сохранить» в нём причина.
    private var live: RecognitionProposal {
        if let current = app.recognition.proposal, current.id == proposal.id { return current }
        return proposal
    }

    private var pickedCandidate: MetaCandidate? {
        proposal.candidates.first { $0.id == picked }
    }

    private var track: LibraryTrack? {
        app.libraryTracks.first { $0.id == proposal.trackID }
    }

    var body: some View {
        let recognition = app.recognition
        NavigationStack {
            Form {
                Section {
                    if let original = proposal.original {
                        Text("«\(original)»").font(.footnote).foregroundStyle(.secondary)
                    }
                    Text(summary).font(.subheadline.weight(.medium))
                    if let note = live.note {
                        Text(note).font(.footnote).foregroundStyle(.red)
                    }
                }
                Section {
                    field("Название", text: $title, confident: verdict?.titleConfident == true)
                    field("Исполнитель", text: $artist, confident: verdict?.artistConfident == true)
                    field("Альбом", text: $album, confident: false)
                    TextField("Год", text: $year)
                        .keyboardType(.numberPad)
                }
                if !proposal.coverChoices.isEmpty {
                    Section("Обложка") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 12) {
                                currentTile
                                ForEach(proposal.coverChoices) { candidate in
                                    coverTile(candidate)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                if !proposal.candidates.isEmpty {
                    Section("Варианты") {
                        ForEach(proposal.candidates) { candidate in
                            candidateRow(candidate)
                        }
                    }
                }
            }
            .navigationTitle("Скачано с YouTube")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Оставить как есть") {
                        Task { await recognition.dismiss() }
                    }
                    .disabled(recognition.isApplying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if recognition.isApplying {
                        ProgressView()
                    } else {
                        Button("Сохранить") {
                            Task { await recognition.accept(edit, coverFrom: coverCandidate) }
                        }
                        .disabled(trimmed(title).isEmpty)
                    }
                }
            }
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
        .onAppear(perform: fillOnce)
    }

    // MARK: - Части

    private var summary: String {
        if let candidate = pickedCandidate {
            let verdict = proposal.verdict(for: candidate)
            if verdict.isConfident { return "Совпало · \(candidate.source.displayName)" }
            return verdict.titleConfident && verdict.artistConfident
                ? "Название и исполнитель совпали, длительность другая — проверь"
                : "Не уверен — проверь поля"
        }
        return live.note == nil ? "Поля из названия видео" : "Поля из названия видео — каталоги не ответили"
    }

    private var verdict: Matcher.Verdict? {
        pickedCandidate.map { proposal.verdict(for: $0) }
    }

    private var coverCandidate: MetaCandidate? {
        proposal.candidates.first { $0.id == cover }
    }

    private var edit: MetadataEdit {
        MetadataEdit(title: trimmed(title), artistName: nonEmpty(artist), albumTitle: nonEmpty(album),
                     year: Int(trimmed(year)).flatMap { (1_000...9_999).contains($0) ? $0 : nil })
    }

    private func field(_ label: String, text: Binding<String>, confident: Bool) -> some View {
        HStack {
            TextField(label, text: text)
            if confident {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("совпало")
            }
        }
    }

    private var currentTile: some View {
        Button {
            cover = nil
        } label: {
            VStack(spacing: 4) {
                CoverImage(sha256: track?.coverSHA256, size: 84)
                    .overlay(selection(cover == nil))
                Text("Текущая").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func coverTile(_ candidate: MetaCandidate) -> some View {
        Button {
            cover = candidate.id
        } label: {
            VStack(spacing: 4) {
                CoverImage(artwork: (candidate.coverPreviewURL ?? candidate.coverURL).map { .remote($0) }, size: 84)
                    .overlay(selection(cover == candidate.id))
                Text(candidate.source.displayName).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func selection(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 84 * 0.08)
            .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 3)
    }

    private func candidateRow(_ candidate: MetaCandidate) -> some View {
        Button {
            fill(from: candidate)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(candidate.title) — \(candidate.artist)")
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Text(details(candidate)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if picked == candidate.id {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
    }

    private func details(_ candidate: MetaCandidate) -> String {
        var parts: [String] = []
        if let album = candidate.album { parts.append(album) }
        if let year = candidate.year { parts.append(String(year)) }
        if let seconds = candidate.durationSeconds {
            var length = Formatting.duration(seconds)
            if let own = proposal.seconds, own != seconds { length += " (видео \(Formatting.duration(own)))" }
            parts.append(length)
        }
        parts.append(candidate.source.displayName)
        return parts.joined(separator: " · ")
    }

    // MARK: - Состояние

    private func fillOnce() {
        guard !filled else { return }
        filled = true
        if let id = proposal.selected, let candidate = proposal.candidates.first(where: { $0.id == id }) {
            fill(from: candidate)
        } else {
            title = proposal.cleaned.title
            artist = proposal.cleaned.artist ?? track?.artistName ?? ""
        }
    }

    private func fill(from candidate: MetaCandidate) {
        picked = candidate.id
        title = candidate.title
        artist = candidate.artist
        album = candidate.album ?? ""
        year = candidate.year.map(String.init) ?? ""
        if candidate.coverURL != nil { cover = proposal.coverChoices.first { $0.coverURL == candidate.coverURL }?.id }
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func nonEmpty(_ text: String) -> String? {
        let value = trimmed(text)
        return value.isEmpty ? nil : value
    }
}
