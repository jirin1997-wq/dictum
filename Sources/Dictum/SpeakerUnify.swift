import Foundation

/// One voice, one label.
///
/// Measured on saved meetings (2026-11-18): two samples of the same person score 0.82–0.94 (cosine of the
/// voice embeddings), samples of different people 0.05–0.37; audit 2026-11-23: different people in one meeting at
/// most 0.55, one person split in two at 0.79 (2026-11-19 Host 3 / Jan Šebek). Audit 2026-11-30: one person split
/// at 0.7455 (Roman, Host 4 / Host 5 on 11-26) and 0.709 (11-27), different people in one meeting at most 0.30 and
/// across all saved voices at most 0.56. So 0.70 merges on its own and 0.62 is only offered. A room with several
/// people is several voices, so nothing is ever merged by the number of participants. Only generic labels
/// ("Osoba 2", "Host 1", "Ostatní") are ever renamed; "Já" and names stay.
enum SpeakerUnify {
    static let autoThreshold: Float = 0.70
    static let suggestThreshold: Float = 0.62
    /// A microphone voice merges into a named person (whose channel is unknown) only from here.
    static let micToNamedThreshold: Float = 0.85

    /// True for a label made of date words ("Wednesday Nov", "Pondělí 18"): never a person.
    /// "Jan Šebek" is a person: a three-letter month counts only next to a number (see TeamsParticipants.looksLikeDate).
    static func isDateLabel(_ label: String) -> Bool {
        TeamsParticipants.looksLikeDate(label)
    }

    // MARK: - Labels in transcript lines

    /// Speaker label of a transcript line "**Label** _mm:ss_: text", or nil.
    static func label(ofLine line: Substring) -> String? {
        guard line.hasPrefix("**") else { return nil }
        let rest = line.dropFirst(2)
        guard let end = rest.range(of: "**") else { return nil }
        return String(rest[..<end.lowerBound])
    }

    /// Renames speakers line by line (no chained replacements: A→B and B→C never turn A into C).
    static func relabel(_ markdown: String, _ map: [String: String]) -> String {
        guard !map.isEmpty else { return markdown }
        return markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let old = label(ofLine: line), let new = map[old], new != old else { return String(line) }
            return "**\(new)**" + line.dropFirst(old.count + 4)
        }
        .joined(separator: "\n")
    }

    /// Labels used in a transcript, in order of first appearance.
    static func labels(in markdown: String) -> [String] {
        var seen: [String] = []
        for line in markdown.split(separator: "\n") {
            if let name = label(ofLine: line), !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    /// "Osoba N" is a voice at the microphone, "Host N" and "Ostatní" voices of the call. The same voice on both is the
    /// call heard through the loudspeakers, not one person (2026-11-19: "Host 2 → Osoba 2, 0.89" put remote lines under
    /// a microphone label next to their own loudspeaker copies). Named people may sit on either channel.
    static func crossesChannels(_ a: String, _ b: String) -> Bool {
        func channel(_ label: String) -> Int? {
            if label.hasPrefix("Osoba ") { return 0 }
            if label.hasPrefix("Host ") || label == "Ostatní" { return 1 }
            return nil
        }
        guard let x = channel(a), let y = channel(b) else { return false }
        return x != y
    }

    /// Longest sample per label (a merged file can hold several samples under one label).
    static func bestSamples(_ samples: [SpeakerSample]) -> [String: SpeakerSample] {
        var best: [String: SpeakerSample] = [:]
        for sample in samples where sample.seconds > (best[sample.label]?.seconds ?? -1) {
            best[sample.label] = sample
        }
        return best
    }

    /// Next free generic label, e.g. "Osoba 5" when "Osoba 1"…"Osoba 4" exist.
    static func freeLabel(avoiding used: Set<String>) -> String {
        var n = 1
        while used.contains("Osoba \(n)") { n += 1 }
        return "Osoba \(n)"
    }

    // MARK: - Merging meeting parts

    /// Gives every part's speakers labels that are consistent across the parts: a generic voice that matches
    /// a voice of an earlier part takes its label, a generic voice that matches none gets a label of its own,
    /// so two different people never share "Host 1". Returns the relabelled parts and the merged samples.
    static func unify(parts: [(markdown: String, samples: [SpeakerSample])]) -> (parts: [String], samples: [SpeakerSample]) {
        var known: [SpeakerSample] = []      // one sample per label of the merged meeting
        var used = Set<String>()
        var out: [String] = []

        for part in parts {
            let samples = bestSamples(part.samples)
            var map: [String: String] = [:]
            var taken = Set<String>()          // labels this part already maps to
            for old in labels(in: part.markdown) {
                if old == "Já" || !SpeakerNaming.isGeneric(old) {
                    map[old] = old
                    taken.insert(old)
                    continue
                }
                var target: String?
                if let sample = samples[old] {
                    let match = known
                        .filter { $0.label != "Já" && !taken.contains($0.label) && !crossesChannels(old, $0.label) }
                        .map { ($0.label, cosine($0.embedding, sample.embedding)) }
                        .filter { $0.1 >= autoThreshold }
                        .max { $0.1 < $1.1 }
                    target = match?.0
                }
                if target == nil {
                    target = used.contains(old) || taken.contains(old) ? freeLabel(avoiding: used.union(taken)) : old
                }
                map[old] = target
                taken.insert(target!)
            }
            out.append(relabel(part.markdown, map))
            for (old, new) in map {
                used.insert(new)
                guard let sample = samples[old] else { continue }
                if let index = known.firstIndex(where: { $0.label == new }) {
                    if sample.seconds > known[index].seconds {
                        known[index] = SpeakerSample(label: new, embedding: sample.embedding, seconds: sample.seconds)
                    }
                } else {
                    known.append(SpeakerSample(label: new, embedding: sample.embedding, seconds: sample.seconds))
                }
            }
        }
        return (out, known)
    }

    // MARK: - One meeting

    /// Pairs of labels in one meeting whose voices match: `from` (generic) can be merged into `into`.
    /// Best match per generic label, strongest first.
    static func sameVoicePairs(_ samples: [SpeakerSample], threshold: Float) -> [(from: String, into: String, score: Float)] {
        let best = bestSamples(samples)
        var pairs: [(from: String, into: String, score: Float)] = []
        for (label, sample) in best where SpeakerNaming.isGeneric(label) {
            // Prefer a named speaker, then the generic label with the most speech.
            let candidates = best.values
                .filter { $0.label != label && $0.label != "Já" && !crossesChannels(label, $0.label) }
                .map { (other: $0, score: cosine($0.embedding, sample.embedding)) }
                // A named label has no channel: a microphone voice ("Osoba N") joins a named person only far above the
                // loudspeaker range (a loudspeaker copy measured 0.75 to the remote voice on 2026-11-26).
                .filter { $0.score >= (label.hasPrefix("Osoba ") && !SpeakerNaming.isGeneric($0.other.label) ? max(threshold, micToNamedThreshold) : threshold) }
            guard let pick = candidates.max(by: { a, b in
                let aNamed = !SpeakerNaming.isGeneric(a.other.label), bNamed = !SpeakerNaming.isGeneric(b.other.label)
                if aNamed != bNamed { return !aNamed }
                return a.other.seconds < b.other.seconds
            }) else { continue }
            // Merge the shorter generic voice into the longer one, not both ways.
            if SpeakerNaming.isGeneric(pick.other.label), pick.other.seconds < sample.seconds { continue }
            pairs.append((label, pick.other.label, pick.score))
        }
        return pairs.sorted { $0.score > $1.score }
    }

    /// Renames `from` to `into` in a transcript and its voice samples. Returns false when nothing changed.
    @discardableResult
    static func merge(_ from: String, into: String, transcript url: URL) -> Bool {
        guard from != into, let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let renamed = relabel(text, [from: into])
        guard renamed != text else { return false }
        try? renamed.write(to: url, atomically: true, encoding: .utf8)
        let sidecar = SpeakerSample.sidecarURL(for: url)
        if let data = try? Data(contentsOf: sidecar),
           let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data) {
            let cleaned = mergedSamples(samples, from: from, into: into)
            if let out = try? JSONEncoder().encode(cleaned) { try? out.write(to: sidecar, options: .atomic) }
        }
        return true
    }

    /// The voice samples after `from` was merged into `into`: one sample for `into`, the longest of the two.
    /// Into "Já" the user's own sample stays and the merged voice is dropped: a line given to the user by hand may be
    /// another person's voice (a phone caller on the loudspeaker), and it must never stand for the user's voice.
    static func mergedSamples(_ samples: [SpeakerSample], from: String, into: String) -> [SpeakerSample] {
        guard from != into else { return samples }
        if into == "Já" {
            let own = samples.filter { $0.label == "Já" }
            let keep = own.max { $0.seconds < $1.seconds }
            var kept = false
            return samples.filter { sample in
                if sample.label == from { return false }
                guard sample.label == "Já" else { return true }
                guard !kept, sample.seconds == keep?.seconds else { return false }
                kept = true
                return true
            }
        }
        let moved = samples.map { $0.label == from ? SpeakerSample(label: into, embedding: $0.embedding, seconds: $0.seconds) : $0 }
        // Keep the longest sample of the merged label only.
        let best = bestSamples(moved)
        var seen = Set<String>()
        return moved.filter { sample in
            guard sample.label == into else { return true }
            guard !seen.contains(into), sample.seconds == best[into]?.seconds else { return false }
            seen.insert(into)
            return true
        }
    }

    /// Merges every generic voice that clearly matches another voice of the meeting (score ≥ `autoThreshold`, 0.70).
    /// Returns the merges done, for the log.
    @discardableResult
    static func mergeSameVoices(transcript url: URL) -> [(from: String, into: String, score: Float)] {
        var done: [(from: String, into: String, score: Float)] = []
        // One merge at a time: each merge changes the samples the next pair is computed from.
        for _ in 0..<12 {
            guard let data = try? Data(contentsOf: SpeakerSample.sidecarURL(for: url)),
                  let samples = try? JSONDecoder().decode([SpeakerSample].self, from: data),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { break }
            // Only voices that still have lines: a sample whose lines were renamed (Teams names) or dropped
            // (echo) would otherwise be picked first, change nothing, and block every other merge.
            let present = Set(labels(in: text))
            guard let pair = sameVoicePairs(samples.filter { present.contains($0.label) }, threshold: autoThreshold).first,
                  merge(pair.from, into: pair.into, transcript: url) else { break }
            done.append(pair)
        }
        return done
    }
}
