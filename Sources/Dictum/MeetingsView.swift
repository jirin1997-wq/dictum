import AppKit
import SwiftUI

/// Meetings: one aligned left column (record button, today's calendar, search, list) and the transcript on the right.
struct MeetingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var folderDialog = FolderDialogState.shared
    @ObservedObject private var layout = MeetingsLayoutState.shared
    @ObservedObject private var speakerDialog = SpeakerDialogState.shared
    @ObservedObject private var editDialog = EditDialogState.shared
    @ObservedObject private var titleEdit = TitleEditState.shared
    @ObservedObject private var askDraft = AskDraft.shared
    @ObservedObject private var transcriptSearch = TranscriptSearch.shared
    @ObservedObject private var transcriptFocus = TranscriptFocus.shared
    @ObservedObject private var detailTab = MeetingDetailTab.shared
    @ObservedObject private var nameDrafts = SpeakerNameDrafts.shared
    @ObservedObject private var libraryDraft = LibraryAskDraft.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            // The list takes up to 300 pt; the transcript gets the rest, never less than 340 pt.
            // Nav (~190) + list (300) + divider (1) + detail (340) = 831 pt, inside the 860 pt window minimum.
            // A wider list (340) left the detail column 357 pt wide at 860 pt and clipped its buttons.
            sidebarColumn
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 300)
                .frame(maxHeight: .infinity)
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .frame(width: 1)
            detailColumn
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $folderDialog.showNewFolder) {
            FolderNameSheet(model: model)
        }
        .sheet(isPresented: $speakerDialog.showRename) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("Pojmenovat mluvčího"))
                    .font(.fig(18, .semibold))
                Text(L10n.t(speakerDialog.voiceSaved
                    ? "Hlas se uloží a příště se pozná automaticky."
                    : "U této schůzky není uložený vzorek hlasu. Uloží se jen přepis."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                if !speakerDialog.suggestions.isEmpty {
                    Text(L10n.t("Účastníci z Teams"))
                        .font(.fig(11, .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    FlowChips(names: speakerDialog.suggestions) { speakerDialog.name = $0 }
                }
                TextField(L10n.t("Jméno"), text: $speakerDialog.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 320)
                HStack {
                    Spacer()
                    Button(L10n.t("Zrušit")) { speakerDialog.showRename = false }
                        .keyboardShortcut(.cancelAction)
                    Button(L10n.t("Uložit")) {
                        model.nameSpeaker(label: speakerDialog.label, name: speakerDialog.name)
                        speakerDialog.showRename = false
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(speakerDialog.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(22)
        }
        .sheet(isPresented: $editDialog.show) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.t("Upravit repliku"))
                    .font(.fig(18, .semibold))
                TextEditor(text: $editDialog.text)
                    .font(.fig(14))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minWidth: 480, minHeight: 150)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )
                Toggle(L10n.t("Naučit se opravená slova pro příště"), isOn: $editDialog.learn)
                    .font(.fig(13))
                HStack {
                    Spacer()
                    Button(L10n.t("Zrušit")) { editDialog.show = false }
                        .keyboardShortcut(.cancelAction)
                    Button(L10n.t("Uložit")) {
                        if let entry = editDialog.entry {
                            model.editEntry(entry, in: editDialog.url, text: editDialog.text, learn: editDialog.learn)
                        }
                        editDialog.show = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
        }
    }

    // MARK: - Left column

    private var columnTitle: some View {
        Text(L10n.t("Schůzky"))
            .font(.fig(30, .bold))
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var headerButtons: some View {
        Button {
            model.section = .settings
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .help(L10n.t("Nastavení"))
        Button {
            model.importMeetingsFromPanel()
        } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .help(L10n.t("Importovat přepis (.md) nebo nahrávku Dictum (.wav)"))
        compactRecordButton
    }

    private var sidebarColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title and buttons on one row when the column is wide enough, otherwise the buttons
            // go under the title. The title never breaks inside the word ("Meeti / ngs").
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    columnTitle
                    Spacer(minLength: 0)
                    headerButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    columnTitle
                    HStack(spacing: 10) {
                        headerButtons
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.top, 6)

            if model.isMeetingRecording {
                recordingCard
            }
            calendarCard
            tabRow
            if layout.searchOpen {
                searchField
            }
            if layout.searchOpen || model.personFilter != nil {
                peopleChips
            }

            if layout.tab == 0 {
                folderChips
                ScrollView { notesList }
            } else {
                ScrollView { folderList }
            }
            libraryAskBar
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
    }

    private var recordButton: some View {
        Button {
            model.toggleMeeting()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: model.isMeetingRecording ? "stop.fill" : "record.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .symbolEffect(.pulse, isActive: model.isMeetingRecording)
                Text(model.isMeetingRecording
                     ? L10n.t("Ukončit")
                     : (model.isFinalizing ? L10n.t("Zpracovávám…") : L10n.t("Spustit schůzku")))
                    .font(.fig(15, .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                Capsule().fill(model.isMeetingRecording ? Theme.red : Theme.accentDeep)
            )
            .shadow(color: (model.isMeetingRecording ? Theme.red : Theme.accentDeep).opacity(0.3), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(model.isFinalizing)
    }

    /// Small light pill in the header, like "Start Notetaker" in Flow.
    private var compactRecordButton: some View {
        Button {
            model.toggleMeeting()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: model.isMeetingRecording ? "stop.fill" : "record.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.isMeetingRecording ? Theme.red : .primary)
                Text(model.isMeetingRecording ? L10n.t("Ukončit Notetaker") : L10n.t("Spustit Notetaker"))
                    .font(.fig(13, .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .disabled(model.isFinalizing)
    }

    /// Live card while recording: a pulsing red dot, the meeting's name and what it hears, the running counter, and
    /// level bars that follow the real loudness of the microphone and the call. There is no stop button here: "Ukončit
    /// Notetaker" sits right above the card, and a second one next to it would only be a bigger target to hit by mistake.
    /// The bars redraw at most 15 times a second, and only while this card is on screen.
    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                // A solid red dot in a soft halo, with a ring that grows out of the dot and fades, every 1.6 s
                // (a PhaseAnimator: no @State needed). With Reduce Motion only the still dot and halo remain.
                ZStack {
                    Circle()
                        .fill(Theme.red.opacity(0.2))
                        .frame(width: 16, height: 16)
                    if !reduceMotion {
                        Circle()
                            .fill(Theme.red)
                            .frame(width: 20, height: 20)
                            .phaseAnimator([false, true]) { ring, grown in
                                ring.scaleEffect(grown ? 1 : 0.4).opacity(grown ? 0 : 0.5)
                            } animation: { grown in
                                grown ? .easeOut(duration: 1.6) : .linear(duration: 0.01)
                            }
                    }
                    Circle()
                        .fill(Theme.red)
                        .frame(width: 8, height: 8)
                }
                .frame(width: 18, height: 18)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.recordingTitle ?? L10n.t("Nahrávám schůzku"))
                        .font(.fig(14, .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // The full name on hover: the card leaves room for about 15 characters next to the counter.
                        .help(model.recordingTitle ?? L10n.t("Nahrávám schůzku"))
                    Text(model.recordingSourceLine)
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 6)
                if let start = model.recordingClockStart {
                    RecordingClock(start: start, size: 17)
                }
            }
            LevelBars(bars: 24, color: Theme.live, barToGap: 1.0) { model.recordingLevel() }
                .frame(height: 26)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(L10n.t("Hlasitost nahrávání"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Theme.live.opacity(0.08))
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
        .animation(.easeOut(duration: 0.2), value: model.isMeetingRecording)
    }

    /// Today's meetings from the calendar, without free/busy statuses (MeetingTitles.agenda; the sources drop all-day events).
    private var agenda: [CalendarEvent] { MeetingTitles.agenda(model.calendarEvents) }

    /// Today's Outlook events. Tap one to record it under its subject.
    private var calendarCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            caption(L10n.t("Dnes v kalendáři"))
            if !model.calendarConnected {
                // Empty state like Flow's "Connect calendar": icon, one line, one button.
                VStack(spacing: 10) {
                    Image(systemName: "calendar")
                        .font(.system(size: 22, weight: .regular))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("Kalendář není připojen."))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                    Button(L10n.t("Připojit kalendář")) {
                        UserDefaults.standard.set(PreferencesView.Category.connections.rawValue, forKey: "preferencesCategory")
                        model.section = .settings
                    }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else if agenda.isEmpty {
                Text(L10n.t("Dnes žádné schůzky."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(agenda.prefix(3)) { event in
                    Button {
                        model.recordCalendarEvent(event)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(event.title)
                                    .font(.fig(13, .semibold))
                                    .lineLimit(1)
                                Text(event.start, format: .dateTime.hour().minute())
                                    .font(.fig(11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            if let url = event.joinURL {
                                Image(systemName: "video.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .onTapGesture { NSWorkspace.shared.open(url) }
                            }
                            Image(systemName: "record.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.accentDeep)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.secondary.opacity(0.07))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 16)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(L10n.t("Hledat ve schůzkách a lidech"), text: $model.meetingQuery)
                .textFieldStyle(.plain)
                .font(.fig(14))
                // Enter on a query that is one person's name, word for word, narrows the list to that person. A word
                // that only looks like a form of a name ("nové" and Eva Nová) stays a text search.
                .onSubmit {
                    guard model.personFilter == nil else { return }
                    let found = model.peopleDirectory().filter { MeetingPeople.namesExactly(model.meetingQuery, name: $0.name) }
                    if found.count == 1 { choosePerson(found[0].name) }
                }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    /// People under the search: the chosen person (a click clears it); otherwise the people the query names, or,
    /// before anything is typed, the people of most meetings. A click narrows the list to that person's meetings.
    @ViewBuilder private var peopleChips: some View {
        if let person = model.personFilter {
            HStack(spacing: 6) {
                Button {
                    model.personFilter = nil
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(person)
                            .font(.fig(12, .semibold))
                            .lineLimit(1)
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Theme.accentDeep.opacity(0.13)))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Zrušit filtr osoby"))
                Spacer(minLength: 0)
            }
        } else {
            let query = model.meetingQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let directory = model.peopleDirectory()
            let shown = query.isEmpty ? Array(directory.prefix(8)) : MeetingPeople.matching(query, in: directory)
            if !shown.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Image(systemName: "person.2")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .help(L10n.t("Lidé ze schůzek"))
                        ForEach(shown) { person in
                            Button {
                                choosePerson(person.name)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(person.name)
                                        .font(.fig(12, .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(person.meetings)")
                                        .font(.fig(11))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.secondary.opacity(0.08)))
                            }
                            .buttonStyle(.plain)
                            .help(L10n.t("Jen schůzky s touto osobou") + " · " + L10n.f("Schůzek: %d", person.meetings))
                        }
                    }
                }
            }
        }
    }

    /// Narrows the list to a person. A query that only named that person has done its job and is cleared, so the
    /// list shows all their meetings; a query about something else stays and searches within them.
    private func choosePerson(_ name: String) {
        if MeetingPeople.matches(model.meetingQuery, name: name) { model.meetingQuery = "" }
        model.personFilter = name
    }

    /// Folder filter: "Vše" plus one chip per folder, and a "+" chip to create one.
    private var folderChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                folderChip(L10n.t("Vše"), value: nil)
                ForEach(model.folders, id: \.self) { name in
                    folderChip(name, value: name)
                }
                Button {
                    folderDialog.pendingMove = nil
                    folderDialog.newFolderName = ""
                    folderDialog.showNewFolder = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.secondary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(L10n.t("Nová složka"))
            }
        }
    }

    private func folderChip(_ title: String, value: String?) -> some View {
        let selected = model.folderFilter == value
        return Button {
            model.folderFilter = value
        } label: {
            Text(title)
                .font(.fig(12, selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.accentDeep : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(selected ? Theme.accentDeep.opacity(0.13) : Color.secondary.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }

    /// Underline tabs above the list, like the Flow Notetaker: "Záznamy" (meetings) and "Složky" (folders).
    private var tabRow: some View {
        HStack(spacing: 20) {
            tabButton(L10n.t("Záznamy"), index: 0)
            tabButton(L10n.t("Složky"), index: 1)
            Spacer(minLength: 0)
            Button {
                layout.searchOpen.toggle()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(layout.searchOpen ? Theme.accentDeep : .secondary)
            }
            .buttonStyle(.plain)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.secondary.opacity(0.12)).frame(height: 1)
        }
    }

    private func tabButton(_ title: String, index: Int) -> some View {
        let selected = layout.tab == index
        return Button {
            layout.tab = index
        } label: {
            VStack(spacing: 6) {
                Text(title)
                    .font(.fig(14, selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Theme.accentDeep : .secondary)
                Rectangle()
                    .fill(selected ? Theme.accentDeep : Color.clear)
                    .frame(height: 2)
            }
        }
        .buttonStyle(.plain)
    }

    private var notesList: some View {
        // Day headers scroll with the list. Pinned, the transparent header sat over the rows scrolling under it
        // ("Thursday, November 19" printed across "Thank"); the column has no solid colour to give it.
        LazyVStack(alignment: .leading, spacing: 4) {
            if model.meetings.isEmpty {
                emptyList
            }
            ForEach(groupedMeetings, id: \.title) { group in
                Section {
                    ForEach(group.items) { meeting in
                        meetingRowButton(meeting)
                    }
                } header: {
                    caption(group.title)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.clear)
                }
            }
        }
    }

    /// Folders tab: "new folder" row, then one row per folder with its meeting count. Tap opens the folder.
    private var folderList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                folderDialog.pendingMove = nil
                folderDialog.newFolderName = ""
                folderDialog.showNewFolder = true
            } label: {
                Label(L10n.t("Nová složka"), systemImage: "plus")
                    .font(.fig(13, .semibold))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)

            if model.folders.isEmpty {
                Text(L10n.t("Zatím žádné složky."))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
            }
            ForEach(model.folders, id: \.self) { name in
                folderRow(name)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func folderRow(_ name: String) -> some View {
        let count = model.meetings.filter { $0.url.deletingLastPathComponent().lastPathComponent == name }.count
        return Button {
            model.folderFilter = name
            layout.tab = 0
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.accentDeep)
                    .frame(width: 22)
                Text(name)
                    .font(.fig(13, .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(count)")
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.07))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("Zatím žádné schůzky"))
                .font(.fig(14, .semibold))
            Text(L10n.t("Spusť první schůzku nebo ji nech detekovat z Teams."))
                .font(.fig(12))
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    private func meetingRowButton(_ meeting: AppModel.MeetingFile) -> some View {
        let selected = model.selected == meeting
        // The row of the meeting being recorded, selected or not.
        let recording = model.recordingFile == meeting.url
        let hovered = layout.hoveredURL == meeting.url
        return Button {
            model.selected = meeting
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(recording ? Theme.live.opacity(0.12) : Color.primary.opacity(0.06))
                        .frame(width: 40, height: 40)
                    if recording {
                        // Small live level bars instead of the document icon.
                        LevelBars(bars: 5, color: Theme.live, barToGap: 1.5) { model.recordingLevel() }
                            .frame(width: 22, height: 16)
                    } else {
                        Image(systemName: "doc.text")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(selected ? Theme.accentDeep : .secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title)
                        .font(.fig(15, selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.accentDeep : .primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(meeting.date, format: .dateTime.hour().minute())
                            .font(.fig(11))
                            .foregroundStyle(.secondary)
                        if let tag = folderTag(for: meeting) {
                            Text(tag)
                                .font(.fig(10, .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                    }
                    // Searching: the line of the transcript, summary or notes that matched, or else the person the query
                    // names.
                    if !meeting.title.localizedStandardContains(model.meetingQuery.trimmingCharacters(in: .whitespaces)) {
                        if let snippet = model.searchSnippet(for: meeting.url, query: model.meetingQuery) {
                            Text(snippet)
                                .font(.fig(11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else if let snippet = model.topicSnippet(for: meeting.url, query: model.meetingQuery) {
                            Text(snippet)
                                .font(.fig(11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else if let person = model.personMatching(model.meetingQuery, in: meeting.url) {
                            Text(L10n.f("S osobou: %@", person))
                                .font(.fig(11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                if recording, let start = model.recordingClockStart {
                    RecordingClock(start: start, size: 14)
                }
            }
            .padding(.leading, 10)
            // Room on the right for the "..." button, so a long title does not run under it.
            .padding(.trailing, hovered || selected ? 44 : 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Theme.accentDeep.opacity(0.13) : (hovered ? Color.primary.opacity(0.05) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            // "..." shows on hover or on the open row, like the row actions in Flow.
            // Outside the row button, so it takes its own clicks.
            Menu {
                meetingActions(meeting)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(0.08)))
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .padding(.trailing, 12)
            .opacity(hovered || selected ? 1 : 0)
            .allowsHitTesting(hovered || selected)
        }
        .onHover { inside in
            if inside {
                layout.hoveredURL = meeting.url
            } else if layout.hoveredURL == meeting.url {
                layout.hoveredURL = nil
            }
        }
        .contextMenu { meetingActions(meeting) }
        // A row filtered out while hovered gets no exit event; clear its hover state here.
        .onDisappear {
            if layout.hoveredURL == meeting.url { layout.hoveredURL = nil }
        }
    }

    /// Actions for one meeting. Shared by the row's context menu and its "..." button.
    @ViewBuilder
    private func meetingActions(_ meeting: AppModel.MeetingFile) -> some View {
        Button(L10n.t("Sdílet celý přepis…")) { model.shareTranscript(meeting) }
        Button(L10n.t("Kopírovat celý přepis")) { model.copyTranscript(meeting) }
        Divider()
        Menu(L10n.t("Sloučit s…")) {
            ForEach(model.meetings.filter { $0 != meeting }.prefix(40)) { other in
                Button("\(other.title) · \(other.date.formatted(date: .abbreviated, time: .shortened))") {
                    model.mergeMeetings([meeting, other])
                }
            }
        }
        Button(L10n.t("Přejmenovat")) {
            model.selected = meeting
            titleEdit.draft = meeting.title
            titleEdit.url = meeting.url
            titleEdit.editing = true
        }
        .disabled(model.isRecordingFile(meeting.url))
        Button(L10n.t("Smazat schůzku…"), role: .destructive) {
            model.deleteMeeting(meeting)
        }
        Menu(L10n.t("Přesunout do složky")) {
            Button(L10n.t("Kořen (bez složky)")) { model.moveMeeting(meeting, toFolder: nil) }
            ForEach(model.folders, id: \.self) { name in
                Button(name) { model.moveMeeting(meeting, toFolder: name) }
            }
            Divider()
            Button(L10n.t("Nová složka")) {
                folderDialog.pendingMove = meeting
                folderDialog.newFolderName = ""
                folderDialog.showNewFolder = true
            }
        }
    }

    /// Folder name shown as a tag on the row, only in "All" (no folder filter). Top-level meetings get no tag.
    private func folderTag(for meeting: AppModel.MeetingFile) -> String? {
        guard model.folderFilter == nil else { return nil }
        let name = meeting.url.deletingLastPathComponent().lastPathComponent
        return model.folders.contains(name) ? name : nil
    }

    private func caption(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.fig(11, .semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
    }

    // MARK: - Detail

    /// Detail of the open meeting, one page: title, chips, tabs (own notes, transcript, summary) and the
    /// question box at the bottom. Only the open tab is shown, so the summary or the transcript gets the
    /// whole height instead of sharing it with every other panel.
    /// The height measured is the space the column is given, not its content: measured on the content, an
    /// answer card that overflowed made the column taller and its own limit higher (review of 2026-12-16).
    private var detailColumn: some View {
        GeometryReader { geometry in
            detailStack
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .onChange(of: geometry.size.height, initial: true) { libraryDraft.detailHeight = geometry.size.height }
        }
    }

    private var detailStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = model.detectedMeeting {
                teamsBanner(title)
                    .padding(.bottom, 14)
            }
            // The cards take the height they need first (up to their scroll limits), the open meeting the rest:
            // without the priority the answer was cut after four lines and showed one source (2026-12-16).
            if !model.libraryQuestion.isEmpty {
                libraryAnswerCard
                    .layoutPriority(1)
                    .padding(.bottom, 16)
            }
            if libraryDraft.text.trimmingCharacters(in: .whitespaces).count >= 2 {
                librarySearchCard(query: libraryDraft.text)
                    .layoutPriority(1)
                    .padding(.bottom, 16)
            }

            if let selected = model.selected {
                header(for: selected)
                    .id(selected.url)
                detailTabs(for: selected)
                    .padding(.top, 18)
                tabContent(for: selected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, 16)
                askBar(for: selected)
                    .padding(.top, 10)
            } else {
                ContentUnavailableView(
                    L10n.t("Vyber schůzku"),
                    systemImage: "text.bubble",
                    description: Text(L10n.t("Přepis se zobrazí tady."))
                )
                .frame(maxHeight: .infinity)
            }
        }
        .padding(26)
    }

    /// Open tab of this meeting. A meeting opened for the first time shows its summary when it has one,
    /// otherwise the transcript (a recording meeting has no summary yet).
    private func currentTab(for meeting: AppModel.MeetingFile) -> MeetingDetailTab.Tab {
        if let chosen = detailTab.tab(for: meeting.url) { return chosen }
        // Fixed per meeting, so an automatic summary that lands later never flips the page under the reader:
        // the summary tab when a summary exists or one can be made, the transcript while recording or
        // when no language model can summarize.
        if model.isMeetingRecording && model.selected?.url == meeting.url { return .transcript }
        return model.summary.isEmpty && !model.canWriteSummaries ? .transcript : .summary
    }

    /// Tabs under the header, underlined like the list tabs on the left.
    private func detailTabs(for meeting: AppModel.MeetingFile) -> some View {
        let current = currentTab(for: meeting)
        return HStack(alignment: .bottom, spacing: 22) {
            detailTabButton(L10n.t("Moje poznámky"), symbol: nil, tab: .notes, current: current, meeting: meeting)
            detailTabButton(L10n.t("Přepis"), symbol: nil, tab: .transcript, current: current, meeting: meeting)
            detailTabButton(L10n.t("Shrnutí"), symbol: "sparkles", tab: .summary, current: current, meeting: meeting)
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.secondary.opacity(0.14)).frame(height: 1)
        }
    }

    private func detailTabButton(_ title: String, symbol: String?, tab: MeetingDetailTab.Tab,
                                 current: MeetingDetailTab.Tab, meeting: AppModel.MeetingFile) -> some View {
        let selected = tab == current
        return Button {
            detailTab.select(tab, for: meeting.url)
        } label: {
            VStack(spacing: 8) {
                HStack(spacing: 5) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text(title)
                        .font(.fig(14, selected ? .semibold : .medium))
                }
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                Rectangle()
                    .fill(selected ? Theme.accentDeep : Color.clear)
                    .frame(height: 2)
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func tabContent(for meeting: AppModel.MeetingFile) -> some View {
        switch currentTab(for: meeting) {
        case .notes:
            VStack(alignment: .leading, spacing: 12) {
                notesEditor
                // While this meeting records, the last lines of the live transcript stay in view under the notes.
                if model.isMeetingRecording, model.selected?.url == meeting.url, !model.entries.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        caption(L10n.t("Živý přepis"))
                        ForEach(model.entries.suffix(3)) { entry in
                            Text("\(entry.speaker): \(entry.text)")
                                .font(.fig(12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { detailTab.select(.transcript, for: meeting.url) }
                    .help(L10n.t("Otevřít celý přepis"))
                }
            }
        case .transcript:
            VStack(alignment: .leading, spacing: 12) {
                unnamedSpeakersCard(for: meeting)
                speakerStrip(for: meeting)
                HStack(spacing: 6) {
                    transcriptSearchField
                    summaryBarButton("doc.on.doc", help: L10n.t("Kopírovat celý přepis")) { model.copyTranscript(meeting) }
                        .foregroundStyle(.secondary)
                        .disabled(model.entries.isEmpty)
                    summaryBarButton("square.and.arrow.up", help: L10n.t("Sdílet celý přepis…")) { model.shareTranscript(meeting) }
                        .foregroundStyle(.secondary)
                        .disabled(model.entries.isEmpty)
                }
                ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if model.entries.isEmpty {
                            Text(L10n.t("Přepis je zatím prázdný."))
                                .font(.fig(14))
                                .foregroundStyle(.secondary)
                        } else {
                            let entries = TranscriptSearch.filter(model.entries, query: transcriptSearch.query)
                            let speakers = AppModel.orderedSpeakers(model.entries)
                            // The people to pick from, only while a name above a line is open (reads the participants file).
                            let renaming = nameDrafts.editing.flatMap { key in
                                model.entries.first { "line:\($0.index)" == key }
                            }
                            let suggestions = renaming.map { model.speakerSuggestions(for: $0.speaker) } ?? []
                            // Shared-screen screenshots between the lines, where they were taken (not while searching).
                            let slots = transcriptSearch.query.isEmpty ? MeetingScreens.slots(model.screens, entries: entries) : [:]
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                                ForEach(slots[index] ?? []) { screen in
                                    screenCard(screen, meeting: meeting)
                                }
                                TranscriptBubble(
                                    entry: entry,
                                    showHeader: index == 0 || entries[index - 1].speaker != entry.speaker || slots[index] != nil,
                                    onEdit: { editDialog.open(entry, url: meeting.url) },
                                    onDelete: { model.deleteEntry(entry) },
                                    onInlineSave: { text in model.editEntry(entry, in: meeting.url, text: text, learn: false) },
                                    onRenameSpeaker: { name in model.nameSpeaker(label: entry.speaker, name: name) },
                                    nameSuggestions: renaming?.index == entry.index ? suggestions : [],
                                    onPickSpeaker: { pick in model.pickSpeaker(label: entry.speaker, pick) },
                                    moveTargets: speakers,
                                    onMoveLine: { target in model.moveEntry(entry, to: target) },
                                    onSplitLine: { range, target in model.splitEntry(entry, range: range, to: target) }
                                )
                                .id(entry.index)
                                // The line a search result opened: marked until another one is opened.
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Theme.accent.opacity(transcriptFocus.index == entry.index ? 0.16 : 0))
                                        .padding(-4)
                                )
                            }
                            ForEach(slots[entries.count] ?? []) { screen in
                                screenCard(screen, meeting: meeting)
                            }
                        }
                    }
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: transcriptFocus.request) { _, _ in
                    guard let index = transcriptFocus.index else { return }
                    DispatchQueue.main.async {
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(index, anchor: .center) }
                    }
                }
                .onAppear {
                    guard let index = transcriptFocus.index else { return }
                    DispatchQueue.main.async { proxy.scrollTo(index, anchor: .center) }
                }
                }
            }
        case .summary:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    answerCard
                    // The summary names someone the recognizer could not ("Osoba 33"): naming them here fixes both.
                    if model.unnamedSpeakers.contains(where: { AppModel.mentions($0.label, in: model.summary) }) {
                        unnamedSpeakersCard(for: meeting, onlyInSummary: true)
                    }
                    summaryContent(for: meeting)
                }
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Speakers of the open transcript whose names get their colour in the summary. "Já" and "Ostatní" are
    /// left plain: "já" is also an ordinary word, "Ostatní" no person.
    private var summarySpeakers: [String] {
        Array(Set(model.entries.map(\.speaker))).filter { $0 != "Já" && $0 != "Ostatní" }.sorted()
    }

    /// Summary tab: a bar with the reading time and actions, then the summary itself. Without a summary,
    /// a short note and the button that makes one.
    @ViewBuilder
    private func summaryContent(for meeting: AppModel.MeetingFile) -> some View {
        if model.summary.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Theme.accentDeep)
                Text(L10n.t("Shrnutí zatím není."))
                    .font(.fig(16, .semibold))
                Text(model.entries.isEmpty
                     ? L10n.t("Shrnutí půjde udělat, až bude v přepisu řeč.")
                     : L10n.t("Udělám z přepisu a tvých poznámek krátký přehled: o čem se mluvilo, co se rozhodlo a co dál."))
                    .font(.fig(13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(model.isSummarizing ? L10n.t("Shrnuji…") : L10n.t("Shrnout")) {
                    model.summarizeSelected()
                }
                .buttonStyle(PaletteButtonStyle(prominent: true))
                .disabled(model.isSummarizing || model.entries.isEmpty)
                .fixedSize()
            }
            .padding(.top, 8)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                summaryBar
                SummaryCards(markdown: model.summary, speakers: summarySpeakers)
            }
        }
    }

    /// Bar above the summary: reading time, search in the transcript, copy, summarize again.
    private var summaryBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "lightbulb")
                .font(.system(size: 12, weight: .medium))
            Text(L10n.f("%d MIN ČTENÍ", SummaryCards.readingMinutes(model.summary)))
                .font(.fig(11, .semibold))
                .tracking(1.0)
            Spacer(minLength: 8)
            if model.isSummarizing {
                ProgressView().controlSize(.small)
            }
            summaryBarButton("magnifyingglass", help: L10n.t("Hledat v přepisu")) {
                if let url = model.selected?.url { detailTab.select(.transcript, for: url) }
            }
            summaryBarButton("doc.on.doc", help: L10n.t("Kopírovat shrnutí")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.summary, forType: .string)
            }
            summaryBarButton("arrow.clockwise", help: L10n.t("Znovu shrnout")) {
                model.summarizeSelected()
            }
            .disabled(model.isSummarizing || model.entries.isEmpty)
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    private func summaryBarButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// Answer to the last question about this meeting, above the summary.
    @ViewBuilder
    private var answerCard: some View {
        if !model.answer.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accentDeep)
                    caption(L10n.t("Odpověď"))
                }
                Text(model.answer)
                    .font(.fig(14))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.accent.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accent.opacity(0.18), lineWidth: 1))
        }
    }

    /// Question box at the bottom of the page: one rounded field with a send button. The answer opens the
    /// summary tab, where it shows above the summary.
    private func askBar(for meeting: AppModel.MeetingFile) -> some View {
        let canSend = !model.isAsking && !askDraft.text.trimmingCharacters(in: .whitespaces).isEmpty
        let send = {
            guard canSend else { return }
            model.askSelected(askDraft.text)
            // Only a question really sent opens the summary tab, where its answer shows.
            if model.isAsking { detailTab.select(.summary, for: meeting.url) }
        }
        return HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.accentDeep)
            TextField(L10n.t("Zeptej se na cokoli…"), text: $askDraft.text)
                .textFieldStyle(.plain)
                .font(.fig(14))
                .onSubmit(send)
            if model.isAsking {
                ProgressView().controlSize(.small)
            }
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(canSend ? Color.black : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(canSend ? Theme.accent : Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help(L10n.t("Zeptat se"))
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 1))
    }

    /// A screenshot of a screen shared in the meeting, between the transcript lines of its time. A click opens it;
    /// the text read from it shows on hover.
    private func screenCard(_ screen: MeetingScreen, meeting: AppModel.MeetingFile) -> some View {
        let url = MeetingScreens.imageURL(screen, for: meeting.url)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 11, weight: .medium))
                Text(L10n.f("Sdílená obrazovka · %@", screen.time))
                    .font(.fig(11, .semibold))
            }
            .foregroundStyle(.secondary)
            if let image = VideoImages.image(MeetingScreens.thumbnailURL(screen, for: meeting.url), maxPixel: 800) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 400, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.10), lineWidth: 1))
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(url) }
        .help(screen.ocrText.isEmpty ? L10n.t("Otevřít snímek") : String(screen.ocrText.prefix(400)))
        .contextMenu {
            Button(L10n.t("Otevřít snímek")) { NSWorkspace.shared.open(url) }
            Button(L10n.t("Zobrazit ve Finderu")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            if !screen.ocrText.isEmpty {
                Button(L10n.t("Kopírovat text ze snímku")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(screen.ocrText, forType: .string)
                }
            }
            Divider()
            Button(L10n.t("Smazat snímek"), role: .destructive) { model.removeScreen(screen) }
        }
    }

    /// Search box above the transcript. Filters the lines by text or speaker, case and diacritics ignored.
    private var transcriptSearchField: some View {
        let total = model.entries.count
        let shown = TranscriptSearch.filter(model.entries, query: transcriptSearch.query).count
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(L10n.t("Hledat v přepisu…"), text: $transcriptSearch.query)
                .textFieldStyle(.plain)
                .font(.fig(13))
            if !transcriptSearch.query.isEmpty {
                Text("\(shown) / \(total)")
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
                Button {
                    transcriptSearch.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
    }

    /// Speakers found in the open transcript, each with a menu of the people from the Teams call.
    /// Choosing a name renames every line of that speaker at once.
    @ViewBuilder
    private func speakerStrip(for meeting: AppModel.MeetingFile) -> some View {
        // Unnamed speakers have their own card above (with a name field); the strip keeps the named ones.
        let labels = Array(Set(model.entries.map(\.speaker)))
            .filter { $0 != "Já" && !SpeakerNaming.isGeneric($0) }
            .sorted()
        // Speaking time per speaker, the measure of the Overview (MeetingRecord.credited): characters gave long-winded
        // speakers more than their time, and the two places showed different shares for one meeting.
        let shares = MeetingRecord.speechShares(model.entries.map { (speaker: $0.speaker, clock: $0.time, text: $0.text) })
        let mine = shares["Já"] ?? 0
        if (!labels.isEmpty || mine > 0) && !model.isMeetingRecording {
            let people = TeamsParticipants.load(for: meeting.url)
            let suggested = SpeakerNaming.suggestions(
                lines: model.entries.map { (speaker: $0.speaker, text: $0.text) },
                participants: people,
                owner: NSFullUserName()
            )
            VStack(alignment: .leading, spacing: 6) {
                caption(L10n.t("Mluvčí v této schůzce"))
                // Wraps onto more rows instead of running off the right edge.
                FlowLayout(spacing: 8, lineSpacing: 8) {
                    // The user first: how much of the meeting was their own speech.
                    if mine > 0 { myChip(share: mine) }
                    // Merge targets: the other named speakers first, then the unnamed labels of this meeting.
                    let unnamed = AppModel.orderedSpeakers(model.entries).filter(SpeakerNaming.isGeneric)
                    ForEach(labels, id: \.self) { label in
                        speakerChip(label: label, people: people, suggestion: suggested[label],
                                    others: labels.filter { $0 != label } + unnamed,
                                    share: shares[label] ?? 0)
                    }
                }
                // Same voice under two labels: one click joins them.
                ForEach(Array(model.sameVoiceSuggestions().prefix(2)), id: \.from) { pair in
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.merge")
                            .foregroundStyle(TranscriptBubble.color(for: pair.into))
                        Text(L10n.f("%@ a %@ mají stejný hlas.", pair.from, pair.into))
                            .font(.fig(12))
                        Button(L10n.t("Sloučit")) { model.mergeSpeaker(label: pair.from, into: pair.into) }
                            .buttonStyle(PaletteButtonStyle(prominent: false))
                            .controlSize(.small)
                    }
                }
                if labels.contains(where: SpeakerNaming.isGeneric) {
                    Text(suggested.isEmpty
                         ? L10n.t("Klikni na mluvčího a vyber jméno. Uložený hlas se pak pozná i v dalších schůzkách.")
                         : L10n.t("Návrh jména potvrdíš zaškrtnutím. Uložený hlas se pak pozná i v dalších schůzkách."))
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "Já" in the strip with the share of the speech; nothing to rename, so no menu.
    private func myChip(share: Double) -> some View {
        let tint = TranscriptBubble.color(for: "Já")
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(L10n.t("Já"))
                .font(.fig(12, .semibold))
                .foregroundStyle(tint)
            Text(L10n.f("%d %%", max(1, Int((share * 100).rounded()))))
                .font(.fig(11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(tint.opacity(0.14)))
        .help(L10n.t("Kolik z řeči ve schůzce jsi mluvil ty"))
    }

    /// One speaker in the strip, in the speaker's bubble colour. A click turns the name into the same name field as on
    /// the unnamed chips ("Kdo mluvil?"): type another name, or pick another speaker of this meeting (a merge), a
    /// participant or a saved voice. Right click keeps "Jiné jméno…", the colour and a merge. A suggested name (Teams
    /// participant or introduction) shows next to it with a check to accept it.
    @ViewBuilder
    private func speakerChip(label: String, people: [String], suggestion: String?, others: [String], share: Double) -> some View {
        let tint = TranscriptBubble.color(for: label)
        let key = "chip:" + label
        // Read once per render (it loads the Teams participants), for the field and its list.
        let suggestions = nameDrafts.editing == key ? model.speakerSuggestions(for: label) : []
        let pick: (SpeakerSuggestion) -> Void = { picked in
            guard nameDrafts.editing == key else { return }
            nameDrafts.editing = nil
            model.pickSpeaker(label: label, picked)
        }
        HStack(spacing: 4) {
            if nameDrafts.editing == key {
                // The field alone in the row; its list goes under the row (`FlowBelowPrevious`), so the next chips
                // stay right beside the field.
                SpeakerNameEditor(label: label, tint: tint, suggestions: suggestions,
                                  dotSize: 7, fontSize: 12, fieldWidth: 160, showsList: false, rename: { result in
                    // Already closed by a pick from the list: the field only lost focus.
                    guard nameDrafts.editing == key else { return }
                    renameFromField(label: label, key: key, value: result)
                }, pick: pick)
                .padding(.vertical, 2)
            } else {
                Button {
                    nameDrafts.editing = key
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(tint).frame(width: 7, height: 7)
                        Text(label)
                            .font(.fig(12, .semibold))
                            .foregroundStyle(tint)
                        // Share of the speaking time, as on the unnamed chips above (MeetingRecord.speechShares).
                        Text(L10n.f("%d %%", max(1, Int((share * 100).rounded()))))
                            .font(.fig(11))
                            .foregroundStyle(.secondary)
                        if let suggestion {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(suggestion)
                                .font(.fig(12, .medium))
                                .foregroundStyle(.primary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(tint.opacity(0.14)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(L10n.t("Klikni a přepiš jméno. Pravým tlačítkem změníš barvu nebo sloučíš."))
                .contextMenu {
                    if let suggestion {
                        Button(L10n.f("%@ (návrh)", suggestion)) { model.nameSpeaker(label: label, name: suggestion) }
                        Divider()
                    }
                    ForEach(people.filter { $0 != suggestion && $0 != label }, id: \.self) { name in
                        Button(name) { model.nameSpeaker(label: label, name: name) }
                    }
                    if !people.isEmpty { Divider() }
                    Button(L10n.t("Jiné jméno…")) { SpeakerDialogState.shared.ask(label: label) }
                    colorMenu(label)
                    let meSpeaks = model.entries.contains { $0.speaker == "Já" }
                    let targets = SpeakerMenus.mergeTargets(label: label, meSpeaks: meSpeaks, named: others, others: [])
                    if !targets.isEmpty {
                        Divider()
                        Menu(L10n.t("Sloučit s")) {
                            ForEach(targets, id: \.self) { other in
                                Button(other) { model.mergeSpeaker(label: label, into: other) }
                            }
                        }
                    }
                }
                if let suggestion {
                    Button {
                        model.nameSpeaker(label: label, name: suggestion)
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(tint)
                    }
                    .buttonStyle(.plain)
                    .help(L10n.f("Pojmenovat %@ jako %@", label, suggestion))
                }
            }
        }
        if nameDrafts.editing == key {
            SpeakerSuggestionList(label: label, suggestions: suggestions, pick: pick)
                .padding(.leading, 7 + 8)
                .layoutValue(key: FlowBelowPrevious.self, value: true)
        }
    }

    /// "Kdo mluvil?": one quiet row of chips, one per speaker the recognizer could not name, the most heard
    /// first. Clicking a chip opens a small editor with a sample line and a name field; saving renames the
    /// speaker in the transcript and the summary and keeps the voice for later meetings. Until 2026-11-26 every
    /// speaker had an open name field, which took half the summary tab even when nobody wanted to rename.
    /// `onlyInSummary`: just the speakers the summary mentions (summary tab).
    @ViewBuilder
    private func unnamedSpeakersCard(for meeting: AppModel.MeetingFile, onlyInSummary: Bool = false) -> some View {
        let all = model.unnamedSpeakers.filter { !onlyInSummary || AppModel.mentions($0.label, in: model.summary) }
        if !all.isEmpty && !model.isMeetingRecording {
            let people = TeamsParticipants.load(for: meeting.url)
            let suggested = SpeakerNaming.suggestions(
                lines: model.entries.map { (speaker: $0.speaker, text: $0.text) },
                participants: people,
                owner: NSFullUserName()
            )
            let named = Array(Set(model.entries.map(\.speaker))).filter { !SpeakerNaming.isGeneric($0) && $0 != "Já" }.sorted()
            let shown = nameDrafts.showAll ? all : Array(all.prefix(8))
            FlowLayout(spacing: 6, lineSpacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(L10n.t("Kdo mluvil?"))
                        .font(.fig(12, .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .help(L10n.t("Klikni na mluvčího a přepiš jméno, Enter uloží. Pravým tlačítkem vybereš z účastníků nebo sloučíš. Opraví se přepis i souhrn a hlas se pozná v dalších schůzkách."))
                ForEach(shown) { speaker in
                    unnamedSpeakerChip(speaker, suggestion: suggested[speaker.label], people: people, named: named,
                                       others: all.map(\.label).filter { $0 != speaker.label })
                }
                if all.count > 8 {
                    Button(nameDrafts.showAll ? L10n.t("Zobrazit méně") : L10n.f("+%d dalších", all.count - 8)) {
                        nameDrafts.showAll.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.fig(12, .medium))
                    .foregroundStyle(Theme.accentDeep)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    /// One unnamed speaker as a chip in its colour. A click turns the label into a text field in place:
    /// type the name, Enter saves (transcript, summary and the voice), Esc or an unchanged label leaves it.
    /// Right click offers the Teams participants, the named speakers of this meeting and a merge.
    @ViewBuilder
    private func unnamedSpeakerChip(_ speaker: AppModel.UnnamedSpeaker, suggestion: String?, people: [String],
                                    named: [String], others: [String]) -> some View {
        let tint = TranscriptBubble.color(for: speaker.label)
        let key = "chip:" + speaker.label
        if nameDrafts.editing == key {
            let suggestions = model.speakerSuggestions(for: speaker.label)
            let pick: (SpeakerSuggestion) -> Void = { suggestion in
                guard nameDrafts.editing == key else { return }
                nameDrafts.editing = nil
                model.pickSpeaker(label: speaker.label, suggestion)
            }
            // The same picker as the name above a transcript line: type a name, or pick another speaker of this
            // meeting (merge), a participant or a saved voice. The list goes under the row (`FlowBelowPrevious`).
            SpeakerNameEditor(label: speaker.label, tint: tint, suggestions: suggestions,
                              dotSize: 6, fontSize: 12, fieldWidth: 150, showsList: false, rename: { result in
                // Already closed by a pick from the list: the field only lost focus.
                guard nameDrafts.editing == key else { return }
                renameFromField(label: speaker.label, key: key, value: result)
            }, pick: pick)
            .padding(.vertical, 2)
            SpeakerSuggestionList(label: speaker.label, suggestions: suggestions, pick: pick)
                .padding(.leading, 6 + 8)
                .layoutValue(key: FlowBelowPrevious.self, value: true)
        } else {
            Button {
                nameDrafts.editing = key
            } label: {
                HStack(spacing: 5) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    Text(speaker.label)
                        .font(.fig(12, .semibold))
                        .foregroundStyle(tint)
                    Text(L10n.f("%d %%", max(1, Int((speaker.share * 100).rounded()))))
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                    if let suggestion {
                        // A guess (introduction, "Thank you, Pepo", last one left): shown, accepted with the check.
                        Image(systemName: "arrow.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(L10n.f("%@?", suggestion))
                            .font(.fig(12, .medium))
                            .foregroundStyle(.primary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(tint.opacity(0.12)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(L10n.f("„%@“ · klikni a přepiš jméno", speaker.sample))
            .contextMenu {
                speakerNameMenu(label: speaker.label, suggestion: suggestion, people: people, named: named, others: others)
            }
            if let suggestion {
                Button {
                    model.nameSpeaker(label: speaker.label, name: suggestion)
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(tint)
                }
                .buttonStyle(.plain)
                .help(L10n.f("Pojmenovat %@ jako %@", speaker.label, suggestion))
            }
        }
    }

    /// Ready-made names for a speaker: the suggestion, the Teams participants, a named speaker of this meeting
    /// (the same person under another label) and a merge with another unnamed label.
    @ViewBuilder
    private func speakerNameMenu(label: String, suggestion: String?, people: [String], named: [String],
                                 others: [String]) -> some View {
        if let suggestion {
            Button(L10n.f("%@ (návrh)", suggestion)) { model.nameSpeaker(label: label, name: suggestion) }
            Divider()
        }
        ForEach(people.filter { $0 != suggestion }, id: \.self) { name in
            Button(name) { model.nameSpeaker(label: label, name: name) }
        }
        // The user first when they speak in this meeting: a voice the recognizer split off them is merged back.
        let meSpeaks = model.entries.contains { $0.speaker == "Já" }
        let same = SpeakerMenus.samePerson(label: label, meSpeaks: meSpeaks, named: named, people: people)
        if !same.isEmpty {
            Divider()
            Section(L10n.t("Stejný člověk jako")) {
                ForEach(same, id: \.self) { name in
                    Button(name) { model.mergeSpeaker(label: label, into: name) }
                }
            }
        }
        let targets = SpeakerMenus.mergeTargets(label: label, meSpeaks: meSpeaks, named: named, others: others)
        if !targets.isEmpty {
            Divider()
            Menu(L10n.t("Sloučit s")) {
                ForEach(targets, id: \.self) { other in
                    Button(other) { model.mergeSpeaker(label: label, into: other) }
                }
            }
        }
        colorMenu(label)
    }

    /// "Barva" in a speaker's menu: the colour of their name and bubbles, kept for the name in every meeting.
    /// "Já" keeps the green.
    @ViewBuilder
    private func colorMenu(_ label: String) -> some View {
        if label != "Já" {
            Divider()
            Menu(L10n.t("Barva")) {
                ForEach(TranscriptBubble.palette.indices, id: \.self) { index in
                    Button(((TranscriptBubble.meetingColors[label] ?? TranscriptBubble.paletteIndex(for: label)) == index ? "✓ " : "")
                           + L10n.t(TranscriptBubble.palette[index].name)) {
                        TranscriptBubble.setColor(index, for: label)
                        model.objectWillChange.send()
                    }
                }
            }
        }
    }

    /// End of an in-place rename. Nil (Esc), an empty field or the unchanged label only close the field.
    private func renameFromField(label: String, key: String, value: String?) {
        if nameDrafts.editing == key { nameDrafts.editing = nil }
        let name = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != label else { return }
        model.nameSpeaker(label: label, name: name)
    }

    /// Your own notes for the open meeting, the whole tab. Saved as you type, next to the transcript.
    private var notesEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: Binding(
                get: { model.meetingNotes },
                set: { model.updateNotes($0) }
            ))
            .font(.fig(15))
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            // Empty notes show a hint; the hint ignores clicks so the editor still takes focus.
            if model.meetingNotes.isEmpty {
                Text(L10n.t("Napiš si poznámky k schůzce…"))
                    .font(.fig(15))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .allowsHitTesting(false)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.07))
        )
    }

    /// Serif face for the meeting name, the one place the page uses it.
    static let titleSize: CGFloat = 30
    static var titleNSFont: NSFont {
        let base = NSFont.systemFont(ofSize: titleSize, weight: .medium)
        return base.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: titleSize) } ?? base
    }

    /// Meeting name. Click to rename in place: Enter saves, Esc cancels. Not offered while the meeting is recording.
    @ViewBuilder
    private func titleView(_ meeting: AppModel.MeetingFile) -> some View {
        if titleEdit.editing && titleEdit.url == meeting.url {
            // Same look as the plain title: no box, the name is typed in place. The field takes the cursor
            // at once; Enter or clicking elsewhere saves, Esc cancels.
            InlineTitleField(text: titleEdit.draft, font: Self.titleNSFont) { result in
                titleEdit.editing = false
                if let result { model.renameMeeting(meeting, to: result) }
            }
            .frame(height: 40)
        } else {
            Text(meeting.title)
                .font(.system(size: Self.titleSize, weight: .medium, design: .serif))
                .lineLimit(2)
                .contentShape(Rectangle())
                .onTapGesture {
                    // Click the name to type a new one. Not while this meeting is recording.
                    guard !(model.isMeetingRecording && model.selected == meeting) else { return }
                    titleEdit.draft = meeting.title
                    titleEdit.url = meeting.url
                    titleEdit.editing = true
                }
                .help(L10n.t("Klikni pro přejmenování"))
        }
    }

    /// Title on its own line at full width; below it the chips (date, folder, status) and, on the right,
    /// the arrows to the previous and next meeting and the "…" menu.
    private func header(for meeting: AppModel.MeetingFile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            titleView(meeting)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                // In a narrow column the date chip goes first, then the folder chip; arrows and "…" always stay.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { dateChip(meeting); folderChip(meeting); statusChips(meeting) }
                    HStack(spacing: 8) { folderChip(meeting); statusChips(meeting) }
                    HStack(spacing: 8) { statusChips(meeting) }
                }
                Spacer(minLength: 8)
                meetingStepButtons(meeting)
                moreMenu(meeting)
            }
            if !model.hasVoiceProfile {
                Text(L10n.t("Tvůj hlas zatím neznám. Naučím se ho z diktování, stačí pár vět."))
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func dateChip(_ meeting: AppModel.MeetingFile) -> some View {
        Text(meeting.date, format: .dateTime.day().month(.abbreviated).hour().minute())
            .font(.fig(12, .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.14), lineWidth: 1))
            .help(meeting.date.formatted(.dateTime.weekday(.wide).day().month().year().hour().minute()))
            .fixedSize()
    }

    /// "Nahrávání" while this meeting records, "Zpřesňuji přepis…" while its second pass runs.
    @ViewBuilder
    private func statusChips(_ meeting: AppModel.MeetingFile) -> some View {
        if model.isMeetingRecording && model.selected?.url == meeting.url {
            HStack(spacing: 5) {
                Circle().fill(Theme.red).frame(width: 7, height: 7)
                Text(L10n.t("Nahrávání"))
                    .font(.fig(12, .semibold))
                    .foregroundStyle(Theme.red)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Theme.red.opacity(0.12)))
            .fixedSize()
        }
        if model.canResumeRecording(meeting) {
            Button { model.resumeRecording(of: meeting) } label: {
                HStack(spacing: 5) {
                    Circle().fill(Theme.red).frame(width: 7, height: 7)
                    Text(L10n.t("Pokračovat v nahrávání"))
                        .font(.fig(12, .semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Theme.red.opacity(0.12)))
                .overlay(Capsule().stroke(Theme.red.opacity(0.35), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.red)
            .help(L10n.t("Nahrává dál a po zastavení připojí záznam na konec této schůzky."))
            .fixedSize()
        }
        if model.refining.contains(meeting.url) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L10n.t("Zpřesňuji přepis…"))
                    .font(.fig(12, .semibold))
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
        }
    }

    /// Folder chip: the meeting's folder, or a dashed "add to folder" chip. Opens the folder menu.
    private func folderChip(_ meeting: AppModel.MeetingFile) -> some View {
        let parent = meeting.url.deletingLastPathComponent().lastPathComponent
        let folder = model.folders.contains(parent) ? parent : nil
        return Menu {
            Button(L10n.t("Kořen (bez složky)")) { move(meeting, toFolder: nil) }
                .disabled(folder == nil)
            ForEach(model.folders, id: \.self) { name in
                Button((name == folder ? "✓ " : "") + name) { move(meeting, toFolder: name) }
            }
            Divider()
            Button(L10n.t("Nová složka")) {
                folderDialog.pendingMove = meeting
                folderDialog.newFolderName = ""
                folderDialog.showNewFolder = true
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11, weight: .medium))
                Text(folder ?? L10n.t("Přidat do složky"))
                    .font(.fig(12, .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 140, alignment: .leading)
                    .fixedSize(horizontal: folder == nil, vertical: false)
            }
            .foregroundStyle(folder == nil ? Color.secondary : Theme.accentDeep)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(folder == nil ? Color.primary.opacity(0.18) : Theme.accentDeep.opacity(0.4),
                            style: StrokeStyle(lineWidth: 1, dash: folder == nil ? [3, 3] : []))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isMeetingRecording && model.selected == meeting)
        .help(L10n.t("Přesunout do složky"))
    }

    /// Moves the meeting and keeps its open tab: the move changes the file's URL, which keys the tab.
    private func move(_ meeting: AppModel.MeetingFile, toFolder name: String?) {
        let tab = currentTab(for: meeting)
        model.moveMeeting(meeting, toFolder: name)
        if let moved = model.selected, moved.url != meeting.url { detailTab.select(tab, for: moved.url) }
    }

    /// Meetings in the order of the list on the left (newest first, the current filter applied).
    private var listedMeetings: [AppModel.MeetingFile] {
        groupedMeetings.flatMap(\.items)
    }

    /// Up and down arrows: open the meeting above or below this one in the list.
    private func meetingStepButtons(_ meeting: AppModel.MeetingFile) -> some View {
        let list = listedMeetings
        // By file: the selected value can hold an older heading than the refreshed list.
        let index = list.firstIndex(where: { $0.url == meeting.url })
        let above = index.flatMap { $0 > 0 ? list[$0 - 1] : nil }
        // A meeting filtered out of the list steps into the list from its top.
        let below = index.map { $0 + 1 < list.count ? list[$0 + 1] : nil } ?? list.first
        return HStack(spacing: 2) {
            iconButton("chevron.up", help: L10n.t("Novější schůzka")) { if let above { model.selected = above } }
                .disabled(above == nil)
            iconButton("chevron.down", help: L10n.t("Starší schůzka")) { if let below { model.selected = below } }
                .disabled(below == nil)
        }
        .fixedSize()
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// "…" menu: export, transcribe again, remove noise, delete.
    private func moreMenu(_ meeting: AppModel.MeetingFile) -> some View {
        Menu {
            if model.canResumeRecording(meeting) {
                Button(L10n.t("Pokračovat v nahrávání")) { model.resumeRecording(of: meeting) }
                Divider()
            }
            Button(L10n.t("Kopírovat shrnutí")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(model.summary, forType: .string)
            }
            .disabled(model.summary.isEmpty)
            Button(L10n.t("Kopírovat celý přepis")) { model.copyTranscript(meeting) }
                .disabled(model.entries.isEmpty)
            Button(L10n.t("Sdílet celý přepis…")) { model.shareTranscript(meeting) }
                .disabled(model.entries.isEmpty)
                .help(L10n.t("Pošle celý přepis jako textový soubor: Mail, Zprávy, AirDrop, Poznámky…"))
            Button(model.summary.isEmpty ? L10n.t("Shrnout") : L10n.t("Znovu shrnout")) {
                detailTab.select(.summary, for: meeting.url)
                model.summarizeSelected()
            }
            .disabled(model.isSummarizing || model.entries.isEmpty)
            Button(L10n.t("Exportovat")) {
                model.exportSelected()
            }
            .disabled(model.entries.isEmpty)
            .help(L10n.t("Uloží přepis a shrnutí jako jeden Markdown soubor."))
            Divider()
            Button(model.isRetranscribing ? L10n.t("Přepisuji…") : L10n.t("Přepsat znovu")) {
                model.retranscribeSelected()
            }
            .disabled(!model.hasAudio || model.isRetranscribing || model.isMeetingRecording)
            .help(model.hasAudio
                  ? L10n.t("Přepíše schůzku znovu z uloženého zvuku aktuálním modelem")
                  : L10n.t("K této schůzce není uložený zvuk."))
            Button(L10n.t("Odstranit šum")) {
                model.cleanSelectedTranscript()
            }
            .disabled(model.isMeetingRecording || model.isRetranscribing)
            .help(L10n.t("Odstraní řádky, které jsou jen opakované slovo nebo halucinace rozpoznávání. Zálohu uloží."))
            Divider()
            Button(L10n.t("Smazat schůzku"), role: .destructive) {
                model.deleteMeeting(meeting)
            }
            .help(L10n.t("Smazat schůzku (přesune do koše)"))
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.t("Další akce"))
    }

    /// Question box under the meeting list: asks about all meetings at once. The answer shows above the
    /// open meeting on the right, where there is room for it.
    private var libraryAskBar: some View {
        let canSend = !model.isAskingLibrary && !libraryDraft.text.trimmingCharacters(in: .whitespaces).isEmpty
        let send = {
            guard canSend else { return }
            libraryDraft.showAllSources = false
            model.askAllMeetings(libraryDraft.text)
            libraryDraft.text = ""
        }
        return HStack(spacing: 8) {
            TextField(L10n.t("Hledej nebo se zeptej na cokoli ze schůzek…"), text: $libraryDraft.text)
                .textFieldStyle(.plain)
                .font(.fig(13))
                .onSubmit(send)
            if model.isAskingLibrary {
                ProgressView().controlSize(.small)
            }
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(canSend ? Color.black : Color.secondary)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(canSend ? Theme.accent : Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help(L10n.t("Zeptat se na všechny schůzky"))
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 1))
    }

    /// Results of the search under the meeting list, while typing: matching transcript lines and summary points
    /// of all meetings, best first. A click opens the meeting at that line. Enter asks the language model instead.
    private func librarySearchCard(query: String) -> some View {
        let hits = model.searchMeetings(query)
        let meetingsCount = Set(hits.map(\.url)).count
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ")
        formatter.dateFormat = "d. M. yyyy"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accentDeep)
                Text(hits.isEmpty ? L10n.t("Nic nenalezeno") : L10n.f("Nalezeno %d míst ve %d schůzkách", hits.count, meetingsCount))
                    .font(.fig(14, .semibold))
                Spacer(minLength: 8)
                Button {
                    model.askAllMeetings(query)
                    libraryDraft.text = ""
                } label: {
                    Label(L10n.t("Zeptat se ↵"), systemImage: "sparkles")
                        .font(.fig(11, .semibold))
                        .foregroundStyle(Theme.accentDeep)
                }
                .buttonStyle(.plain)
                .disabled(model.isAskingLibrary)
                .help(L10n.t("Odpověď z modelu z nalezených míst, s odkazy na ně"))
                Button {
                    libraryDraft.text = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Zavřít"))
            }
            if !hits.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(hits.enumerated()), id: \.offset) { _, hit in
                            Button {
                                model.openSearchHit(hit)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(hit.title)
                                            .font(.fig(12, .semibold))
                                            .lineLimit(1)
                                        Text(hit.date.map { formatter.string(from: $0) } ?? "")
                                            .font(.fig(11))
                                            .foregroundStyle(.secondary)
                                        Spacer(minLength: 0)
                                    }
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text(hit.isSummary ? L10n.t("Souhrn") : "\(hit.speaker) \(hit.time)")
                                            .font(.fig(12, .medium))
                                            .foregroundStyle(hit.isSummary ? Theme.accentDeep : TranscriptBubble.color(for: hit.speaker))
                                        Text(hit.text)
                                            .font(.fig(13))
                                            .lineLimit(2)
                                            .foregroundStyle(.primary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(L10n.t("Otevřít schůzku na tomto místě"))
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.10), lineWidth: 1))
    }

    /// Answer to a question about all meetings.
    /// - The places it comes from show first, as soon as they are found (before the model answers): numbered,
    ///   meeting, date, speaker and time, the line; a click opens the meeting there.
    /// - The answer cites them as [n]; a click on [n] opens that place.
    /// - Copy (answer with sources), earlier questions of this session to ask again, close.
    private var libraryAnswerCard: some View {
        let excerpts = model.libraryExcerpts
        let meetingsCount = Set(excerpts.map(\.url)).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accentDeep)
                Text(model.libraryQuestion)
                    .font(.fig(14, .semibold))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button {
                    model.copyLibraryAnswer()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .disabled(model.libraryAnswer.isEmpty)
                .help(L10n.t("Kopírovat odpověď a zdroje"))
                Button {
                    model.clearLibraryAnswer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(L10n.t("Zavřít"))
            }
            if model.isAskingLibrary {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(excerpts.isEmpty
                         ? L10n.t("Hledám ve schůzkách…")
                         : L10n.f("Našel jsem %d míst ve %d schůzkách, píšu odpověď…", excerpts.count, meetingsCount))
                        .font(.fig(13))
                        .foregroundStyle(.secondary)
                }
            }
            // Answer and sources scroll together, at most about 40 % of the column, so the open meeting keeps
            // its room in a small window (review of 2026-12-16). A scroll view takes only the height it is
            // given: the estimate of its content, up to that limit.
            let showAnswer = !model.isAskingLibrary && !model.libraryAnswer.isEmpty
            let shown = libraryDraft.showAllSources ? excerpts.count : min(4, excerpts.count)
            let answerHeight = showAnswer
                ? Self.textHeight(model.libraryAnswer, charactersPerLine: max(30, Int(libraryDraft.cardWidth / 7.6)),
                                  lineHeight: 22, limit: .infinity) + 12
                : 0
            let sourcesHeight = excerpts.isEmpty ? 0 : CGFloat(shown) * 58 + 28
            if answerHeight + sourcesHeight > 0 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if showAnswer {
                            Text(Self.linkedAnswer(model.libraryAnswer, sources: excerpts.count))
                                .font(.fig(14))
                                .lineSpacing(3)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .environment(\.openURL, OpenURLAction { url in
                                    guard url.scheme == Self.sourceScheme, let number = Int(url.host ?? ""),
                                          let excerpt = model.libraryExcerpts.first(where: { $0.number == number })
                                    else { return .systemAction }
                                    model.openLibraryExcerpt(excerpt)
                                    return .handled
                                })
                        }
                        if !excerpts.isEmpty {
                            librarySources(excerpts)
                        }
                    }
                }
                .frame(height: min(answerHeight + sourcesHeight, libraryDraft.bodyLimit))
            }
            let earlier = model.libraryRecent.filter { $0 != model.libraryQuestion }.prefix(3)
            if !earlier.isEmpty && !model.isAskingLibrary {
                HStack(spacing: 6) {
                    Text(L10n.t("Dříve:"))
                        .font(.fig(11))
                        .foregroundStyle(.secondary)
                    ForEach(Array(earlier), id: \.self) { question in
                        Button {
                            model.askAllMeetings(question)
                        } label: {
                            Text(question)
                                .font(.fig(11))
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Zeptat se znovu"))
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.accent.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.accent.opacity(0.2), lineWidth: 1))
        .onGeometryChange(for: CGFloat.self) { $0.size.width - 28 } action: { libraryDraft.cardWidth = $0 }
        .onChange(of: model.libraryQuestion) { libraryDraft.showAllSources = false }
    }

    /// Link scheme of the [n] citations in an answer.
    static let sourceScheme = "dictum-zdroj"

    /// The answer with each [n] (of `sources`) as a link to that source, in the accent colour.
    static func linkedAnswer(_ answer: String, sources: Int) -> AttributedString {
        // Each number its own link; a space after "!" so "![3]" is no Markdown image.
        let markdown = answer.replacing(AppModel.citationPattern) { match in
            let numbers = AppModel.citationNumbers(String(match.output.1)).filter { $0 >= 1 && $0 <= sources }
            guard !numbers.isEmpty else { return String(match.output.0) }
            return numbers.map { "[\\[\($0)\\]](\(sourceScheme)://\($0))" }.joined()
        }.replacingOccurrences(of: "![\\[", with: "! [\\[")
        var text = (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(answer)
        for run in text.runs where run.link != nil {
            text[run.range].foregroundColor = Theme.accentDeep
            text[run.range].font = .fig(12, .semibold)
        }
        return text
    }

    /// Numbered places of the answer: the first four, or all when opened.
    private func librarySources(_ excerpts: [AppModel.LibraryExcerpt]) -> some View {
        let shown = libraryDraft.showAllSources ? excerpts : Array(excerpts.prefix(4))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: L10n.language == "en" ? "en_US" : "cs_CZ")
        formatter.dateFormat = "d. M. yyyy"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(model.libraryDirect ? L10n.f("Zdroje (%d)", excerpts.count)
                                         : L10n.t("Nic přímo neodpovídá, beru shrnutí nejnovějších schůzek"))
                    .font(.fig(11, .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if excerpts.count > 4 {
                    Button(libraryDraft.showAllSources ? L10n.t("Méně") : L10n.f("Všechny (%d)", excerpts.count)) {
                        libraryDraft.showAllSources.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.fig(11, .semibold))
                    .foregroundStyle(Theme.accentDeep)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                    ForEach(shown) { excerpt in
                        Button {
                            model.openLibraryExcerpt(excerpt)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(excerpt.number)")
                                    .font(.fig(11, .semibold))
                                    .foregroundStyle(Theme.accentDeep)
                                    .frame(minWidth: 18)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Theme.accent.opacity(0.15)))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(excerpt.title)
                                            .font(.fig(12, .semibold))
                                            .lineLimit(1)
                                        Text(formatter.string(from: excerpt.date))
                                            .font(.fig(11))
                                            .foregroundStyle(.secondary)
                                        if !excerpt.isSummary {
                                            Text("\(excerpt.speaker) \(excerpt.time)")
                                                .font(.fig(11, .medium))
                                                .foregroundStyle(TranscriptBubble.color(for: excerpt.speaker))
                                                .lineLimit(1)
                                        } else {
                                            Text(L10n.t("Souhrn"))
                                                .font(.fig(11, .medium))
                                                .foregroundStyle(Theme.accentDeep)
                                        }
                                    }
                                    Text(excerpt.text)
                                        .font(.fig(12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.t("Otevřít schůzku na tomto místě"))
                    }
            }
        }
    }

    /// Height of `text` wrapped at about `charactersPerLine`, at most `limit`.
    static func textHeight(_ text: String, charactersPerLine: Int, lineHeight: CGFloat, limit: CGFloat) -> CGFloat {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, Int((Double($1.count) / Double(charactersPerLine)).rounded(.up))) }
        return min(CGFloat(lines) * lineHeight + 6, limit)
    }

    private func teamsBanner(_ title: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "video.fill")
                .font(.title3)
                .foregroundStyle(Theme.accentDeep)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("Teams schůzka je otevřená"))
                    .font(.fig(12))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.fig(15, .semibold))
                    .lineLimit(1)
            }
            Spacer()
            Button(L10n.t("Nahrávat")) { model.acceptDetectedMeeting() }
                .buttonStyle(PaletteButtonStyle(prominent: true))
            Button {
                model.dismissDetectedMeeting()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .glassCard(cornerRadius: 16)
    }

    // MARK: - Grouping

    private var filteredMeetings: [AppModel.MeetingFile] {
        var items = model.meetings
        if let folder = model.folderFilter {
            items = items.filter { $0.url.deletingLastPathComponent().lastPathComponent == folder }
        }
        if model.personFilter != nil {
            items = items.filter { model.meetingHasFilteredPerson($0.url) }
        }
        let query = model.meetingQuery
        guard !query.isEmpty else { return items }
        // Name, the query as typed in the content, its topic words in any form across the meeting, then the people
        // (speakers, Teams participants), also in Czech word forms ("Pavlíny"). See AppModel.meetingMatches.
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        return items.filter { model.meetingMatches($0, query: q) }
    }

    private var groupedMeetings: [MeetingGroup] {
        let calendar = Calendar.current
        var groups: [MeetingGroup] = []
        for meeting in filteredMeetings {
            let title = dayTitle(meeting.date, calendar: calendar)
            if let index = groups.firstIndex(where: { $0.title == title }) {
                groups[index].items.append(meeting)
            } else {
                groups.append(MeetingGroup(title: title, items: [meeting]))
            }
        }
        return groups
    }

    private func dayTitle(_ date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return L10n.t("Dnes") }
        if calendar.isDateInYesterday(date) { return L10n.t("Včera") }
        let locale = L10n.language == "en" ? Locale(identifier: "en_US") : Locale(identifier: "cs_CZ")
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(locale))
    }
}

/// "New folder" sheet in the app's own style. Creates the folder and, when a meeting asked for it, moves the meeting in.
private struct FolderNameSheet: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var folderDialog = FolderDialogState.shared

    private var name: String {
        folderDialog.newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Theme.accentDeep.opacity(0.13))
                        .frame(width: 42, height: 42)
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.accentDeep)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("Nová složka"))
                        .font(.fig(18, .semibold))
                    Text(folderDialog.pendingMove == nil
                         ? L10n.t("Složka se zobrazí v seznamu schůzek.")
                         : L10n.t("Vybraná schůzka se přesune do nové složky."))
                        .font(.fig(12))
                        .foregroundStyle(.secondary)
                }
            }
            TextField(L10n.t("Název složky"), text: $folderDialog.newFolderName)
                .textFieldStyle(.plain)
                .font(.fig(14))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.accentDeep.opacity(0.28), lineWidth: 1)
                )
                .onSubmit { create() }
            HStack(spacing: 8) {
                Spacer()
                Button(L10n.t("Zrušit")) { close() }
                    .buttonStyle(PaletteButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("Vytvořit")) { create() }
                    .buttonStyle(PaletteButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 400)
    }

    private func close() {
        folderDialog.showNewFolder = false
        folderDialog.pendingMove = nil
    }

    private func create() {
        guard !name.isEmpty else { return }
        if model.createFolder(named: name), let meeting = folderDialog.pendingMove {
            model.moveMeeting(meeting, toFolder: name)
        }
        close()
    }
}

/// Search text for the open transcript, and the filter itself.
final class TranscriptSearch: ObservableObject {
    static let shared = TranscriptSearch()
    @Published var query = ""

    /// Lines whose text or speaker contains the query. An empty query keeps everything.
    static func filter(_ entries: [AppModel.TranscriptEntry], query: String) -> [AppModel.TranscriptEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.text.localizedStandardContains(q) || $0.speaker.localizedStandardContains(q)
        }
    }
}

/// Text of the question box under the summary. Shared object, like the other drafts.
final class AskDraft: ObservableObject {
    static let shared = AskDraft()
    @Published var text = ""
}

/// Tab chosen in the meeting detail, per meeting. A meeting not opened yet starts on its default tab.
final class MeetingDetailTab: ObservableObject {
    enum Tab { case notes, transcript, summary }
    static let shared = MeetingDetailTab()
    @Published private(set) var tabs: [URL: Tab] = [:]

    func tab(for url: URL) -> Tab? { tabs[url] }

    func select(_ tab: Tab, for url: URL) {
        tabs[url] = tab
    }
}

/// The transcript line a search result opened: the transcript scrolls to it and marks it.
final class TranscriptFocus: ObservableObject {
    static let shared = TranscriptFocus()
    @Published private(set) var index: Int?
    /// Changes on every request, so opening the same line again scrolls again.
    @Published private(set) var request = 0

    func focus(_ index: Int?) {
        self.index = index
        request += 1
    }
}

/// Text of the question box under the meeting list (questions about all meetings).
final class LibraryAskDraft: ObservableObject {
    static let shared = LibraryAskDraft()
    @Published var text = ""
    /// The answer card lists all its sources, not just the first four.
    @Published var showAllSources = false
    /// Text width of the answer card and height of the detail column, measured, for the card's scroll heights.
    @Published var cardWidth: CGFloat = 600
    @Published var detailHeight: CGFloat = 600
    /// Answer and sources together take at most about 40 % of the column (and 520 points), so the open meeting
    /// keeps room in a small window (review of 2026-12-16).
    var bodyLimit: CGFloat { max(140, min(520, detailHeight * 0.4)) }
}

/// Inline title editing of the open meeting.
final class TitleEditState: ObservableObject {
    static let shared = TitleEditState()
    /// Meeting whose name is being edited. Editing shows only for that meeting, so switching meetings
    /// never renames the newly opened one with the old draft.
    @Published var url: URL?
    @Published var editing = false
    @Published var draft = ""
}

/// Transcript line being edited in place (pencil button). Only one line at a time; nil index = none.
final class InlineLineEditState: ObservableObject {
    static let shared = InlineLineEditState()
    @Published var index: Int?
    @Published var text = ""
}

/// Shared state of the "new folder" alert and the pending meeting move. A shared object keeps the
/// view free of `@State`, which this build's toolchain cannot expand.
final class FolderDialogState: ObservableObject {
    static let shared = FolderDialogState()
    @Published var showNewFolder = false
    @Published var newFolderName = ""
    @Published var pendingMove: AppModel.MeetingFile?
}

/// Which tab of the meetings sidebar is open: 0 = "Záznamy" (meetings), 1 = "Složky" (folders).
final class MeetingsLayoutState: ObservableObject {
    static let shared = MeetingsLayoutState()
    @Published var tab = 0
    /// Search field shown under the tabs (opened by the magnifier).
    @Published var searchOpen = false
    /// Row under the pointer. Its "..." button shows only while it is hovered (or selected).
    @Published var hoveredURL: URL?
}

/// Shared state of the "name this speaker" alert. Opened from a transcript bubble's context menu.
/// Names typed into the "Kdo mluvil?" card, by speaker label, and whether the card lists all speakers.
/// Shared object: `@State` does not compile with this toolchain.
final class SpeakerNameDrafts: ObservableObject {
    static let shared = SpeakerNameDrafts()
    @Published var names: [String: String] = [:]
    @Published var showAll = false
    /// The speaker name being rewritten in place: "chip:<label>" for a chip, "line:<index>" for the name above
    /// a transcript line. Nil when none. Opening or closing one clears what was typed into the suggestion list.
    @Published var editing: String? {
        didSet { if editing != oldValue { SpeakerPickerState.shared.reset() } }
    }
}

final class SpeakerDialogState: ObservableObject {
    static let shared = SpeakerDialogState()
    @Published var showRename = false
    @Published var label = ""
    @Published var name = ""
    /// Name typed in Settings → Lidé before recording a person's voice.
    @Published var enrollName = ""
    /// Participants of the open meeting from Teams, offered as one-click names.
    @Published var suggestions: [String] = []
    /// Set by AppModel: the participants of the meeting shown now.
    static var participantsProvider: () -> [String] = { [] }
    /// Whether naming this label also saves a voice (the meeting has a voice sample for it).
    @Published var voiceSaved = true
    /// Set by AppModel: whether the meeting shown now has a voice sample for the label.
    static var voiceProvider: (String) -> Bool = { _ in true }

    func ask(label: String) {
        self.label = label
        name = ""
        suggestions = Self.participantsProvider()
        voiceSaved = Self.voiceProvider(label)
        showRename = true
    }
}

/// Name suggestions as wrapping chips.
struct FlowChips: View {
    let names: [String]
    let action: (String) -> Void

    var body: some View {
        // Simple wrap: rows of chips, each row filled until the width runs out.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rows().enumerated()), id: \.offset) { _, row in
                HStack(spacing: 6) {
                    ForEach(row, id: \.self) { name in
                        Button(name) { action(name) }
                            .buttonStyle(PaletteButtonStyle(prominent: false))
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private func rows() -> [[String]] {
        var result: [[String]] = [[]]
        var length = 0
        for name in names {
            if length + name.count > 34, !(result.last?.isEmpty ?? true) {
                result.append([])
                length = 0
            }
            result[result.count - 1].append(name)
            length += name.count + 4
        }
        return result
    }
}


/// Shows the Markdown summary as a short read: the opening sentences highlighted, then one block per "## "
/// section with its heading and bullets. Inline bold is kept; speakers' names take their transcript colour.
struct SummaryCards: View {
    let markdown: String
    /// Speaker labels of the transcript. Their names in the summary are coloured like their lines.
    var speakers: [String] = []

    private struct Line {
        var text: String
        /// 0 for a top-level bullet, 1 for a bullet indented under it.
        var depth: Int
        /// Plain sentence, not a bullet ("- ").
        var plain: Bool
    }

    private struct Section {
        var title: String
        var lines: [Line] = []
    }

    /// Minutes to read the summary at about 200 words a minute, at least 1.
    static func readingMinutes(_ text: String) -> Int {
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        return max(1, Int((Double(words) / 200).rounded(.up)))
    }

    private var parsed: (sections: [Section], footer: String?) {
        var sections: [Section] = []
        var footer: String?
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: true) {
            // A tab indents like two spaces.
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("### ") {
                // A sub-heading: a bold line inside the current section.
                if sections.isEmpty { sections.append(Section(title: "")) }
                sections[sections.count - 1].lines.append(Line(text: "**" + line.dropFirst(4) + "**", depth: 0, plain: true))
            } else if line.hasPrefix("## ") {
                sections.append(Section(title: String(line.dropFirst(3))))
            } else if line.hasPrefix("# ") {
                continue
            } else if line.hasPrefix("_") && line.hasSuffix("_") {
                footer = String(line.dropFirst().dropLast())
            } else {
                if sections.isEmpty { sections.append(Section(title: "")) }
                let bullet = line.hasPrefix("- ") || line.hasPrefix("* ")
                let text = bullet ? String(line.dropFirst(2)) : line
                sections[sections.count - 1].lines.append(Line(text: text, depth: indent >= 2 ? 1 : 0, plain: !bullet))
            }
        }
        return (sections, footer)
    }

    /// Inline Markdown with the speakers' names coloured. Longer names first, so "Jan Šebek" wins over "Jan".
    private func styled(_ text: String) -> AttributedString {
        var result = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        var coloured: [Range<AttributedString.Index>] = []
        for name in speakers.sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            var start = result.startIndex
            while start < result.endIndex, let range = result[start...].range(of: name) {
                // A longer name coloured before keeps its colour ("Host 10" is not recoloured by "Host 1").
                if !coloured.contains(where: { $0.overlaps(range) }) {
                    result[range].foregroundColor = TranscriptBubble.color(for: name)
                    coloured.append(range)
                }
                start = range.upperBound
            }
        }
        return result
    }

    var body: some View {
        let content = parsed
        VStack(alignment: .leading, spacing: 22) {
            ForEach(Array(content.sections.enumerated()), id: \.offset) { index, section in
                if index == 0 && section.title.isEmpty {
                    // The opening sentences: the gist of the meeting, highlighted.
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                // A summary that starts with bullets keeps them inside the highlighted box.
                                if !line.plain {
                                    Text("•").font(.fig(14, .bold))
                                }
                                Text(styled(line.text))
                                    .font(.fig(15))
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.leading, line.depth == 0 ? 0 : 20)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accent.opacity(0.09)))
                } else {
                    VStack(alignment: .leading, spacing: 9) {
                        if !section.title.isEmpty {
                            Text(styled(section.title))
                                .font(.fig(15, .semibold))
                        }
                        ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                if !line.plain {
                                    Text("•")
                                        .font(.fig(14, .bold))
                                        .foregroundStyle(line.depth == 0 ? Color.primary.opacity(0.7) : Color.secondary)
                                }
                                Text(styled(line.text))
                                    .font(.fig(line.depth == 0 ? 14 : 13))
                                    .lineSpacing(3)
                                    .foregroundStyle(line.depth == 0 ? Color.primary : Color.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.leading, line.depth == 0 ? 4 : 24)
                        }
                    }
                }
            }
            if let footer = content.footer {
                Text(footer)
                    .font(.fig(11))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Shared state of the "edit this line" sheet. Opened from a transcript bubble's context menu.
final class EditDialogState: ObservableObject {
    static let shared = EditDialogState()
    @Published var show = false
    @Published var text = ""
    /// Off by default: the fix is then learned when it comes back, or from the toast's "Naučit se".
    @Published var learn = false
    var entry: AppModel.TranscriptEntry?
    /// The meeting the line belongs to, so a save lands in that file even if the selection moved.
    var url: URL?

    func open(_ entry: AppModel.TranscriptEntry, url: URL?) {
        self.entry = entry
        self.url = url
        learn = false
        text = entry.text
        show = true
    }
}

/// Borderless AppKit text field for renaming in place. SwiftUI's TextField does not take the cursor by itself
/// without @FocusState (which this toolchain cannot expand), so a click on the name opened a field nobody typed
/// into, and clicking away lost the change. This one is first responder at once, with the text selected.
/// `done` gets the new text on Enter or when focus leaves, nil on Esc.
struct InlineTitleField: NSViewRepresentable {
    let text: String
    let font: NSFont
    let done: (String?) -> Void
    /// Optional, for a field with a suggestion list under it: every change of the text, the arrow keys (-1 up, +1 down;
    /// true when the list took the key) and Enter (true when the list picked an item, so `done` is not called).
    var onChange: ((String) -> Void)? = nil
    var onArrow: ((Int) -> Bool)? = nil
    var onReturn: ((String) -> Bool)? = nil
    /// False: leaving the field (a click elsewhere) cancels like Esc, only Enter commits. For a field that doubles as
    /// a search box, where a half-typed "sim" must not become a name.
    var commitOnEndEditing = true

    init(text: String, font: NSFont, onChange: ((String) -> Void)? = nil, onArrow: ((Int) -> Bool)? = nil,
         onReturn: ((String) -> Bool)? = nil, commitOnEndEditing: Bool = true, done: @escaping (String?) -> Void) {
        self.text = text
        self.font = font
        self.done = done
        self.onChange = onChange
        self.onArrow = onArrow
        self.onReturn = onReturn
        self.commitOnEndEditing = commitOnEndEditing
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(done: done)
        coordinator.commitOnEndEditing = commitOnEndEditing
        return coordinator
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        DispatchQueue.main.async {
            // Already editing (the window made it its first responder when it appeared): asking again would end that
            // session, and the end of editing commits and closes the field before anything was typed.
            if field.currentEditor() == nil { field.window?.makeFirstResponder(field) }
            field.currentEditor()?.selectAll(nil)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.done = done
        context.coordinator.onChange = onChange
        context.coordinator.onArrow = onArrow
        context.coordinator.onReturn = onReturn
        context.coordinator.commitOnEndEditing = commitOnEndEditing
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var done: (String?) -> Void
        var onChange: ((String) -> Void)?
        var onArrow: ((Int) -> Bool)?
        var onReturn: ((String) -> Bool)?
        var commitOnEndEditing = true
        private var finished = false

        init(done: @escaping (String?) -> Void) { self.done = done }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                finish(nil)
                return true
            }
            if selector == #selector(NSResponder.insertNewline(_:)) {
                let value = (control as? NSTextField)?.stringValue ?? ""
                if let onReturn, !finished, onReturn(value) {
                    // The list under the field took Enter (picked a person); the field only closes.
                    finished = true
                    return true
                }
                finish(value)
                return true
            }
            if selector == #selector(NSResponder.moveDown(_:)), let onArrow { return onArrow(1) }
            if selector == #selector(NSResponder.moveUp(_:)), let onArrow { return onArrow(-1) }
            return false
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            onChange?(field.stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            finish(commitOnEndEditing ? (notification.object as? NSTextField)?.stringValue : nil)
        }

        private func finish(_ value: String?) {
            guard !finished else { return }
            finished = true
            let callback = done
            DispatchQueue.main.async { callback(value) }
        }
    }
}
