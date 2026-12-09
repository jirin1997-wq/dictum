import AppKit
import ApplicationServices
import Foundation

/// Who is speaking in the Teams call. Read from the call window's accessibility tree every 2 s while a
/// meeting records, kept as `<transcript>.speaking.json` next to the transcript. Local only.
///
/// Teams marks the speaker with a highlight and an audio indicator on the participant's tile. Only a speaking
/// status inside a tile counts (see `TeamsSpeakers.tiles`); the first tree of every meeting goes to the
/// diagnostics log for tuning.
@MainActor
final class SpeakingWatch {
    struct Sample: Codable {
        /// Seconds from the start of the recording.
        let t: Double
        /// Names of the people who were speaking at that moment.
        let names: [String]
    }

    struct File: Codable {
        let start: Date
        let samples: [Sample]
    }

    private var startedAt: Date?
    private var samples: [Sample] = []
    private var timer: Timer?
    private var lastNames: [String] = []
    private var dumped = false
    /// Polls so far, and whether any tile ever carried a speaking status in this meeting.
    private var polls = 0
    private var everSpeaking = false

    func begin(at date: Date) {
        samples = []
        lastNames = []
        dumped = false
        polls = 0
        everSpeaking = false
        startedAt = date
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    /// Ends the watch and writes the timeline next to the transcript. Nothing is written when nobody spoke in the call window.
    func finish(transcript: URL?) {
        timer?.invalidate()
        timer = nil
        defer {
            startedAt = nil
            samples = []
        }
        guard let transcript, let startedAt, !samples.isEmpty else { return }
        let file = File(start: startedAt, samples: samples)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: Self.fileURL(for: transcript), options: .atomic)
        }
    }

    /// Polls before the watch gives up on a call window that never showed a speaking status (2 s each: one minute).
    nonisolated static let pollsWithoutStatus = 30

    /// True when the watch should stop: the first minute passed and no tile ever carried a speaking status.
    nonisolated static func stopsWatching(polls: Int, everSpeaking: Bool) -> Bool {
        !everSpeaking && polls > pollsWithoutStatus
    }

    nonisolated static func fileURL(for transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathExtension("speaking.json")
    }

    private func poll() {
        guard let startedAt else { return }
        polls += 1
        // Each scan walks up to 2 500 accessibility elements of the call window on the main thread. Teams v2 has never
        // shown a speaking status (2026-11-18 … 12-09, not one "[mluvčí] dlaždice" line), so without one in the first
        // minute the watch stops for this meeting. Until 2026-12-09 it went on every 10 s for the whole call.
        if Self.stopsWatching(polls: polls, everSpeaking: everSpeaking) {
            timer?.invalidate()
            timer = nil
            Diagnostics.log("mluvčí", "Teams za první minutu neukázal, kdo mluví; sledování dlaždic končí")
            return
        }
        let scan = TeamsSpeakers.scan()
        if !scan.speaking.isEmpty { everSpeaking = true }
        if !dumped, let dump = scan.dump {
            dumped = true
            Diagnostics.log("mluvčí-strom", dump)
        }
        guard scan.callFound else { return }
        if !scan.speaking.isEmpty {
            samples.append(Sample(t: Date().timeIntervalSince(startedAt), names: scan.speaking))
        }
        if scan.speaking != lastNames {
            lastNames = scan.speaking
            Diagnostics.log("mluvčí", "dlaždice=\(scan.tiles) mluví=\(scan.speaking.isEmpty ? "nikdo" : scan.speaking.joined(separator: ", "))")
        }
    }
}

enum TeamsSpeakers {
    /// Statuses in a tile's accessibility label that say the person is speaking now ("Novák, Jiří, Speaking").
    /// A whole comma-separated part of the label must be one of them, so the button "Show only active speaker"
    /// of the compact call window is no status. Until 2026-11-23 the button counted, and the only parsed tile of the
    /// compact window was "speaking" for the whole meeting.
    static let speakingStatuses: Set<String> = [
        "speaking", "is speaking", "talking", "is talking", "active speaker", "mluví", "hovoří", "aktivní mluvčí"
    ]

    /// Roles of interface controls. Their labels name an action, never a person's state.
    static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXToolbar", "AXTabGroup",
        "AXTextField", "AXTextArea", "AXLink", "AXSlider", "AXComboBox"
    ]

    /// Containers whose label is the window title, never a tile.
    static let containerRoles: Set<String> = ["AXApplication", "AXWindow", "AXWebArea"]

    /// One element of the call window: role, its texts (title, description, help, value) and children.
    struct Node {
        var role: String
        var texts: [String]
        var children: [Node] = []
    }

    struct Tile: Equatable {
        var name: String
        var speaking: Bool
    }

    struct Scan {
        /// A Teams call window was found.
        var callFound = false
        /// Name tiles seen in the call window.
        var tiles = 0
        /// Names of the people whose tile carries a speaking status.
        var speaking: [String] = []
        /// Short description of the tree, only on the first scan of a meeting, for tuning the rules.
        var dump: String?
    }

    /// One pass over the open Teams call windows. Bounded in nodes so it stays cheap.
    static func scan() -> Scan {
        var result = Scan()
        guard AXIsProcessTrusted() else { return result }
        let meeting = TeamsDetector.currentMeeting
        var names: [String] = []
        var speaking: [String] = []
        // The call windows judged at the last Teams check: compact view and the meeting's own window (full gallery).
        for window in TeamsDetector.callWindows {
            result.callFound = true
            var budget = 2_500
            let walk = AXLimits.Walk("dlaždic")
            let tree = node(window, depth: 0, budget: &budget, walk: walk)
            walk.finish()
            let all = tiles(in: tree)
            // A 1:1 call is named after the other person: that tile is a person, not the meeting heading. The tiles
            // are the known people ("Krejčí, Tomáš" is a person when such a tile is there).
            let titleIsPerson = meeting.flatMap { TeamsCall.personTitle($0, known: all.map(\.name)) } != nil
            let found = all.filter { titleIsPerson || !TeamsParticipants.isSamePerson($0.name, meeting) }
            names += found.map(\.name)
            speaking += found.filter(\.speaking).map(\.name)
            // Dump only once the call tiles are on screen: the pre-join screen tells nothing about speakers.
            if result.dump == nil, !found.isEmpty {
                var lines: [String] = []
                var describeBudget = 1_500
                let describeWalk = AXLimits.Walk("výpisu okna")
                describe(window, depth: 0, budget: &describeBudget, walk: describeWalk, lines: &lines)
                describeWalk.finish()
                result.dump = lines.joined(separator: "\n")
            }
        }
        result.tiles = Set(names).count
        result.speaking = Array(Set(speaking)).sorted().filter { !TeamsParticipants.isSamePerson($0, NSFullUserName()) }
        return result
    }

    /// Tiles of a call window: elements whose own label is a person's name ("Kolarova, Jitka (EXT), …").
    /// A tile is speaking only when its own label carries a speaking status, or an element inside it that is
    /// neither a control nor another person's tile does. Nothing outside the tile counts: a marker is never
    /// handed up to a container that happens to hold one parsed name.
    static func tiles(in root: Node) -> [Tile] {
        var found: [Tile] = []
        func visit(_ node: Node) {
            if !controlRoles.contains(node.role), !containerRoles.contains(node.role),
               let name = node.texts.lazy.compactMap({ TeamsParticipants.personName(from: $0) }).first {
                let speaking = node.texts.contains(where: isMarker) || node.children.contains(where: carriesMarker)
                if let index = found.firstIndex(where: { $0.name == name }) {
                    found[index].speaking = found[index].speaking || speaking
                } else {
                    found.append(Tile(name: name, speaking: speaking))
                }
                return
            }
            node.children.forEach(visit)
        }
        visit(root)
        return found
    }

    /// A speaking status inside a tile, on an element that is not a control and not a tile of its own.
    private static func carriesMarker(_ node: Node) -> Bool {
        guard !controlRoles.contains(node.role) else { return false }
        if node.texts.contains(where: { TeamsParticipants.personName(from: $0) != nil }) { return false }
        return node.texts.contains(where: isMarker) || node.children.contains(where: carriesMarker)
    }

    /// True when one comma-separated part of the label is a speaking status.
    static func isMarker(_ text: String) -> Bool {
        text.components(separatedBy: ",").contains {
            speakingStatuses.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    /// The accessibility tree as plain values, bounded in depth and in the number of elements.
    private static func node(_ element: AXUIElement, depth: Int, budget: inout Int, walk: AXLimits.Walk) -> Node {
        budget -= 1
        let texts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
            .compactMap { text(element, $0) }
            .filter { !$0.isEmpty }
        var result = Node(role: text(element, kAXRoleAttribute) ?? "?", texts: texts)
        guard budget > 0, depth < 40, !walk.expired else { return result }
        for child in walk.children(of: element) where budget > 0 && !walk.expired {
            result.children.append(node(child, depth: depth + 1, budget: &budget, walk: walk))
        }
        return result
    }

    /// Lines "role | title | description | help" for the first nodes with text, for the diagnostics log.
    private static func describe(_ element: AXUIElement, depth: Int, budget: inout Int, walk: AXLimits.Walk, lines: inout [String]) {
        guard budget > 0, depth < 30, !walk.expired else { return }
        budget -= 1
        let role = text(element, kAXRoleAttribute) ?? "?"
        var parts = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
            .compactMap { text(element, $0) }
            .map { String($0.prefix(160)) }
        // Chromium's DOM id (e.g. "hangup-button"): tells which element is the Leave button or a tile, for tuning.
        if let id = text(element, "AXDOMIdentifier"), !id.isEmpty { parts.append("id=" + id) }
        if !parts.isEmpty {
            lines.append(String(repeating: " ", count: min(depth, 12)) + role + " | " + parts.joined(separator: " | "))
        }
        for child in walk.children(of: element) {
            describe(child, depth: depth + 1, budget: &budget, walk: walk, lines: &lines)
        }
    }

    private static func text(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

/// Names remote speakers in a finished transcript from the speaking timeline.
///
/// Voice first, Teams second: the refine pass already split the remote side into voices ("Host 1", "Host 2", a
/// person saved in Settings → Lidé). Teams only names those voices, a whole voice at a time, and only when the
/// timeline really tells people apart.
enum SpeakerAttribution {
    /// One transcript line as the attribution sees it.
    struct Line: Equatable {
        let label: String
        /// Seconds from the start of the recording.
        let time: Double
    }

    struct Plan: Equatable {
        /// Voice label → name, for every line of that voice.
        var labels: [String: String] = [:]
        /// Line index → name, for "Ostatní" lines (speech the clustering gave to no voice).
        var lines: [Int: String] = [:]
    }

    /// One name in more than this share of the timeline while the voices say there are several people: the call
    /// window showed one parsed tile, not who was speaking (2026-11-20 and 2026-11-23: one name in 100 % of samples).
    static let degenerateShare = 0.9
    /// Share of a voice's voted lines that must agree on one name.
    static let majority = 0.6
    /// Share of a voice's lines that must have a vote at all.
    static let coverage = 0.5

    /// What to rename. Pure, so it can be tested without files.
    static func plan(lines: [Line], samples: [SpeakingWatch.Sample], owner: String?) -> Plan {
        // "Osoba N" is someone at the user's microphone (or the loudspeakers), never a Teams tile.
        func isRemote(_ label: String) -> Bool {
            label != "Já" && !label.hasPrefix("Osoba ") && !TeamsParticipants.isSamePerson(label, owner)
        }
        let remote = lines.indices.filter { isRemote(lines[$0].label) }
        guard !remote.isEmpty else { return Plan() }

        // How the timeline is spread over names.
        var counts: [String: Int] = [:]
        for sample in samples {
            for name in Set(sample.names) where !TeamsParticipants.isSamePerson(name, owner) { counts[name, default: 0] += 1 }
        }
        let total = counts.values.reduce(0, +)
        guard total > 0 else { return Plan() }
        var linesPerVoice: [String: Int] = [:]
        for index in remote where lines[index].label != "Ostatní" { linesPerVoice[lines[index].label, default: 0] += 1 }
        let voices = linesPerVoice.values.filter { $0 >= 2 }.count
        let topShare = Double(counts.values.max() ?? 0) / Double(total)
        if topShare > degenerateShare, voices >= 2 { return Plan() }

        // A line votes for a name when exactly one person was speaking at its time.
        var result = Plan()
        var votes: [String: [String: Int]] = [:]
        for index in remote {
            let names = Set(samples.filter { abs($0.t - lines[index].time) <= 2 }.flatMap(\.names))
                .filter { !TeamsParticipants.isSamePerson($0, owner) }
            guard names.count == 1, let name = names.first else { continue }
            if lines[index].label == "Ostatní" {
                result.lines[index] = name
            } else {
                votes[lines[index].label, default: [:]][name, default: 0] += 1
            }
        }

        // A generic voice takes the name most of its lines agree on. Named voices (a saved person) keep their name.
        var candidates: [(label: String, name: String, votes: Int)] = []
        for (label, tally) in votes where SpeakerNaming.isGeneric(label) {
            let voted = tally.values.reduce(0, +)
            guard let best = tally.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }),
                  Double(best.value) / Double(voted) >= majority,
                  Double(voted) / Double(linesPerVoice[label] ?? voted) >= coverage else { continue }
            candidates.append((label, best.key, best.value))
        }
        // One name, one voice: the voice with the most agreeing lines gets it; a name already in the transcript is taken.
        var taken = Set(lines.map(\.label).filter { !SpeakerNaming.isGeneric($0) && $0 != "Já" }.map(plain))
        for candidate in candidates.sorted(by: { $0.votes != $1.votes ? $0.votes > $1.votes : $0.label < $1.label })
        where !taken.contains(plain(candidate.name)) {
            result.labels[candidate.label] = candidate.name
            taken.insert(plain(candidate.name))
        }
        return result
    }

    /// Renames the remote voices of a finished transcript after the timeline, and their voice samples with them.
    /// Returns the number of renamed lines.
    static func apply(transcript: URL, owner: String?) -> Int {
        guard let data = try? Data(contentsOf: SpeakingWatch.fileURL(for: transcript)),
              let file = try? JSONDecoder().decode(SpeakingWatch.File.self, from: data),
              let text = try? String(contentsOf: transcript, encoding: .utf8) else { return 0 }
        var rows = text.components(separatedBy: "\n")
        var parsed: [(row: Int, line: Line)] = []
        for (index, row) in rows.enumerated() {
            guard let match = row.firstMatch(of: MeetingMerge.linePattern) else { continue }
            parsed.append((index, Line(label: String(match.1), time: MeetingMerge.seconds(fromClock: String(match.2)))))
        }
        let plan = Self.plan(lines: parsed.map(\.line), samples: file.samples, owner: owner)
        var renamed = 0
        for (index, entry) in parsed.enumerated() {
            guard let name = plan.labels[entry.line.label] ?? plan.lines[index], name != entry.line.label,
                  let match = rows[entry.row].firstMatch(of: MeetingMerge.linePattern) else { continue }
            rows[entry.row] = "**\(name)** _\(match.2)_: \(match.3)"
            renamed += 1
        }
        guard renamed > 0 else { return 0 }
        try? rows.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)
        // The voice samples follow, so merging and naming later still find the voice under its new name.
        let sidecar = SpeakerSample.sidecarURL(for: transcript)
        if !plan.labels.isEmpty, let saved = try? Data(contentsOf: sidecar),
           let samples = try? JSONDecoder().decode([SpeakerSample].self, from: saved) {
            let moved = samples.map { SpeakerSample(label: plan.labels[$0.label] ?? $0.label, embedding: $0.embedding, seconds: $0.seconds) }
            if let out = try? JSONEncoder().encode(moved) { try? out.write(to: sidecar, options: .atomic) }
        }
        return renamed
    }

    private static func plain(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }
}
