import AppKit
import SwiftUI

/// One person offered while a speaker's name is rewritten in place (the name above a transcript line). The recognizer
/// sometimes splits one person into two labels ("Osoba 2" is really Roman Bílý, already named in this meeting), so
/// besides typing a name the user can pick someone: another speaker of this meeting (the two labels are merged), a
/// Teams participant of the meeting, or a saved voice.
struct SpeakerSuggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A speaker of this meeting: picking merges the two labels.
        case speaker
        /// A participant of the meeting from Teams.
        case participant
        /// A saved voice (Settings → Lidé).
        case voice
    }

    let name: String
    let kind: Kind
    var id: String { "\(kind)|\(name)" }
}

enum SpeakerSuggestions {
    /// Everyone to offer for renaming `current`, in this order: the other speakers of the meeting ("Já" first, then as
    /// they first spoke), the Teams participants, the saved voices. Each person once (compared without case and
    /// diacritics), never `current`, and not the user's own name among participants and voices ("Já" stands for them).
    static func build(current: String, speakers: [String], participants: [String], voices: [String],
                      owner: String = "") -> [SpeakerSuggestion] {
        var seen = Set([NameSpelling.fold(current)])
        var result: [SpeakerSuggestion] = []
        func add(_ name: String, _ kind: SpeakerSuggestion.Kind) {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(NameSpelling.fold(clean)).inserted else { return }
            result.append(SpeakerSuggestion(name: clean, kind: kind))
        }
        var ordered: [String] = []
        for speaker in speakers where !ordered.contains(speaker) { ordered.append(speaker) }
        if let me = ordered.firstIndex(of: "Já") { ordered.insert(ordered.remove(at: me), at: 0) }
        for speaker in ordered { add(speaker, .speaker) }
        // The user's own name among the participants and voices is "Já", already offered above.
        if !owner.isEmpty { seen.insert(NameSpelling.fold(owner)) }
        for name in participants { add(name, .participant) }
        for name in voices { add(name, .voice) }
        return result
    }

    /// The suggestions matching what is typed: every word of the query starts a word of the name, compared without case
    /// and diacritics ("sim hor" and "horak" find "Simona Horáková"; "ja" finds "Já"). An empty query, or the
    /// unchanged label the field opened with, keeps them all.
    static func filter(_ suggestions: [SpeakerSuggestion], query: String, current: String = "") -> [SpeakerSuggestion] {
        let words = NameSpelling.fold(query).split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        guard !words.isEmpty, NameSpelling.fold(query) != NameSpelling.fold(current) else { return suggestions }
        return suggestions.filter { suggestion in
            let nameWords = NameSpelling.fold(suggestion.name).split(whereSeparator: { $0 == " " || $0 == "," || $0 == "-" })
            return words.allSatisfy { word in nameWords.contains { $0.hasPrefix(word) } }
        }
    }
}

/// What is typed into the open speaker-name field and which suggestion the arrow keys marked. Its own object, so a
/// keystroke redraws only the list, not the whole transcript. Shared object: `@State` does not compile with this toolchain.
final class SpeakerPickerState: ObservableObject {
    static let shared = SpeakerPickerState()
    @Published var query = ""
    /// Row marked with the arrow keys; nil: Enter keeps the typed name. Only the keyboard sets it: the list opens
    /// right under the name just clicked, and a mouse resting on a row must not turn Enter into a merge.
    @Published var highlight: Int?
    /// Row under the mouse pointer: only tinted.
    @Published var hovered: Int?
    /// Rows shown at most; more are reached by typing.
    static let maxRows = 8

    func reset() {
        query = ""
        highlight = nil
        hovered = nil
    }

    /// The rows the list shows for what is typed into the field of `label`.
    func shown(_ suggestions: [SpeakerSuggestion], label: String) -> [SpeakerSuggestion] {
        Array(SpeakerSuggestions.filter(suggestions, query: query, current: label).prefix(Self.maxRows))
    }
}

/// The speaker's name as an open text field, with a short list of people (`SpeakerSuggestionList`) under it. Typing
/// filters the list; ↑/↓ mark a row, Enter picks it (or keeps the typed name when no row is marked), a click picks a
/// row, Esc or a click elsewhere leaves everything: the field doubles as a search box, so a half-typed name is no name.
/// `showsList`: false when the caller puts the list elsewhere (under the transcript line, so the line stays in view).
struct SpeakerNameEditor: View {
    let label: String
    /// The line's time, shown after the field as in the header it replaces; empty for none.
    var time: String = ""
    let tint: Color
    let suggestions: [SpeakerSuggestion]
    var dotSize: CGFloat = 8
    var fontSize: CGFloat = 13
    var fieldWidth: CGFloat = 180
    var showsList = true
    /// The typed name on Enter; nil on Esc or when the field loses focus.
    let rename: (String?) -> Void
    let pick: (SpeakerSuggestion) -> Void
    @ObservedObject private var picker = SpeakerPickerState.shared

    private var shown: [SpeakerSuggestion] { picker.shown(suggestions, label: label) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(tint)
                    .frame(width: dotSize, height: dotSize)
                InlineTitleField(
                    text: label,
                    font: .systemFont(ofSize: fontSize, weight: .semibold),
                    onChange: { text in
                        picker.query = text
                        picker.highlight = nil
                    },
                    onArrow: { step in
                        let count = shown.count
                        guard count > 0 else { return false }
                        if let current = picker.highlight {
                            let next = current + step
                            picker.highlight = next < 0 ? nil : min(next, count - 1)
                        } else if step > 0 {
                            picker.highlight = 0
                        }
                        return true
                    },
                    onReturn: { _ in
                        guard let index = picker.highlight, shown.indices.contains(index) else { return false }
                        let suggestion = shown[index]
                        picker.reset()
                        pick(suggestion)
                        return true
                    },
                    commitOnEndEditing: false,
                    done: rename
                )
                .frame(width: fieldWidth, height: fontSize + 4)
                .padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint.opacity(0.12)))
                if !time.isEmpty {
                    Text(time)
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            }
            if showsList {
                // Under the field, not under the dot.
                SpeakerSuggestionList(label: label, suggestions: suggestions, pick: pick)
                    .padding(.leading, dotSize + 8)
            }
        }
    }
}

/// The people offered under an open speaker-name field (see `SpeakerNameEditor`), filtered by what is typed there.
/// Empty when nothing matches. A plain card in the page, no shadow: it pushes the content below it, it does not float.
struct SpeakerSuggestionList: View {
    let label: String
    let suggestions: [SpeakerSuggestion]
    let pick: (SpeakerSuggestion) -> Void
    @ObservedObject private var picker = SpeakerPickerState.shared

    var body: some View {
        let shown = picker.shown(suggestions, label: label)
        if !shown.isEmpty {
            list(shown)
        }
    }

    private func list(_ shown: [SpeakerSuggestion]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, suggestion in
                row(suggestion, marked: picker.highlight == index, hovered: picker.hovered == index)
                    .contentShape(Rectangle())
                    // On mouse down: the text field may end editing when the click lands, and a pick on mouse up
                    // would come after the field had already closed the editor.
                    .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                        guard SpeakerNameDrafts.shared.editing != nil else { return }
                        picker.reset()
                        pick(suggestion)
                    })
                    .onHover { inside in
                        if inside { picker.hovered = index } else if picker.hovered == index { picker.hovered = nil }
                    }
            }
            let more = SpeakerSuggestions.filter(suggestions, query: picker.query, current: label).count - shown.count
            if more > 0 {
                Text(L10n.f("+%d dalších, piš jméno", more))
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
            }
        }
        .padding(4)
        .frame(width: 280, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    private func row(_ suggestion: SpeakerSuggestion, marked: Bool, hovered: Bool) -> some View {
        let isSpeaker = suggestion.kind == .speaker
        let dot = isSpeaker ? TranscriptBubble.color(for: suggestion.name) : Color.secondary.opacity(0.5)
        return HStack(spacing: 8) {
            Image(systemName: icon(suggestion.kind))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSpeaker ? dot : .secondary)
                .frame(width: 16)
            Text(suggestion.name)
                .font(.fig(13, isSpeaker ? .semibold : .regular))
                .foregroundStyle(isSpeaker ? dot : .primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(tag(suggestion.kind))
                .font(.fig(11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(marked ? Theme.accent.opacity(0.18) : (hovered ? Color.primary.opacity(0.06) : Color.clear))
        )
    }

    private func icon(_ kind: SpeakerSuggestion.Kind) -> String {
        switch kind {
        case .speaker: "arrow.triangle.merge"
        case .participant: "person.crop.circle"
        case .voice: "waveform"
        }
    }

    private func tag(_ kind: SpeakerSuggestion.Kind) -> String {
        switch kind {
        case .speaker: L10n.t("sloučit")
        case .participant: L10n.t("účastník")
        case .voice: L10n.t("uložený hlas")
        }
    }
}

/// The ready-made targets in a speaker's menu.
enum SpeakerMenus {
    /// "Stejný člověk jako": "Já" first when the user speaks in the meeting, then the named speakers that are not
    /// already offered as Teams participants. Never the label itself.
    static func samePerson(label: String, meSpeaks: Bool, named: [String], people: [String]) -> [String] {
        unique((meSpeaks ? ["Já"] : []) + named.filter { !people.contains($0) }, without: label)
    }

    /// "Sloučit s": "Já" when they speak, the named speakers, then the other labels of the meeting. Never the label itself.
    static func mergeTargets(label: String, meSpeaks: Bool, named: [String], others: [String]) -> [String] {
        unique((meSpeaks ? ["Já"] : []) + named + others, without: label)
    }

    private static func unique(_ names: [String], without label: String) -> [String] {
        var seen = Set([label])
        return names.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
