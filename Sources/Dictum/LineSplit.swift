import Foundation

/// Splitting one transcript line where the recognizer gave a sentence of someone else to the speaker of the line
/// ("…Dobrý den Václave. -Dobrý den. Když prezident…"). The marked part goes to another speaker, the text before and
/// after it stays with the original one, each part as a line of its own. Pure functions, no files.
enum LineSplit {
    struct Part: Equatable {
        let text: String
        /// Characters of the original line before this part (for the estimated time).
        let offset: Int
        /// The part that was marked (goes to the chosen speaker).
        let selected: Bool
    }

    /// Characters a mark may take along at its end: a sentence's punctuation right after the marked words belongs to
    /// them ("Dobrý den" marked in "Dobrý den. Když" takes the full stop).
    static let trailingPunctuation: Set<Character> = [".", ",", "!", "?", "…", ";", ":", ")", "\"", "”", "»"]
    /// Speaker-change marks Whisper writes between two voices ("-Dobrý den."), trimmed off the edges of every part.
    static let dashes: Set<Character> = ["-", "–", "—"]

    /// The line cut into before / marked / after (empty parts dropped). `selection` is a UTF-16 range in `text` (as an
    /// NSTextView reports it). A mark that starts or ends inside a word takes the whole word. Nil when the range is
    /// not in the text or the marked part holds no word.
    static func parts(of text: String, selection: NSRange) -> [Part]? {
        guard selection.length > 0, selection.location != NSNotFound,
              NSMaxRange(selection) <= (text as NSString).length else { return nil }
        // Whole characters only: a range ending inside one (a letter and its combining accent) would leave a lone
        // accent at the start of the next part.
        let snapped = (text as NSString).rangeOfComposedCharacterSequences(for: selection)
        guard let range = Range(snapped, in: text) else { return nil }
        var lower = range.lowerBound
        var upper = range.upperBound
        func isWord(_ index: String.Index) -> Bool { text[index].isLetter || text[index].isNumber }
        // Inside a word at the start: back to its first letter.
        while lower > text.startIndex, lower < text.endIndex, isWord(lower), isWord(text.index(before: lower)) {
            lower = text.index(before: lower)
        }
        // A mark that starts on what closes the sentence before (". -Dobrý den"): the punctuation stays with that
        // sentence, the spaces and the speaker dash go.
        while lower < upper, trailingPunctuation.contains(text[lower]) || text[lower].isWhitespace || dashes.contains(text[lower]) {
            lower = text.index(after: lower)
        }
        // Inside a word at the end: on to its last letter, then any punctuation that closes it.
        while upper > text.startIndex, upper < text.endIndex, isWord(upper), isWord(text.index(before: upper)) {
            upper = text.index(after: upper)
        }
        while upper < text.endIndex, trailingPunctuation.contains(text[upper]) {
            upper = text.index(after: upper)
        }
        let pieces: [(Substring, String.Index, Bool)] = [
            (text[text.startIndex..<lower], text.startIndex, false),
            (text[lower..<upper], lower, true),
            (text[upper..<text.endIndex], upper, false)
        ]
        var result: [Part] = []
        for (piece, start, selected) in pieces {
            let cleaned = clean(piece)
            guard cleaned.contains(where: { $0.isLetter || $0.isNumber }) else {
                if selected { return nil }
                continue
            }
            result.append(Part(text: cleaned, offset: text.distance(from: text.startIndex, to: start), selected: selected))
        }
        return result
    }

    /// A part without the spaces and speaker dashes on its edges ("-Dobrý den." → "Dobrý den.", "Václave. -" → "Václave.").
    static func clean(_ piece: Substring) -> String {
        var piece = piece
        while let first = piece.first, first.isWhitespace || dashes.contains(first) { piece.removeFirst() }
        while let last = piece.last, last.isWhitespace || dashes.contains(last) { piece.removeLast() }
        return String(piece)
    }

    /// Start times of the parts, in seconds. The first part keeps the line's time; a later one is placed by its share
    /// of the characters between this line and the next one (`next`), or 0.4 s per word before it when there is no
    /// later line (or the next one is not later). Never earlier than the part before it.
    static func times(start: TimeInterval, next: TimeInterval?, text: String, offsets: [Int]) -> [TimeInterval] {
        let total = max(text.count, 1)
        var result: [TimeInterval] = []
        for (position, offset) in offsets.enumerated() {
            var time = start
            if position > 0 {
                if let next, next > start {
                    time = start + (next - start) * Double(offset) / Double(total)
                } else {
                    let words = text.prefix(offset).split(whereSeparator: \.isWhitespace).count
                    time = start + 0.4 * Double(words)
                }
            }
            result.append(max(time, result.last ?? time))
        }
        return result
    }

    /// The transcript with line `index` (counted among the "**Speaker** _mm:ss_: text" lines) cut in up to three
    /// lines: before the mark (its speaker), the mark (`target`), after it (its speaker again), separated by blank lines
    /// like the rest of the file. `lineIndex` is the new index of the marked line. Nil when that line is not the expected
    /// one any more (the file changed after the view read it), the index is out of range or nothing would change.
    /// One line a split wrote: its stamp and text (the speaker may be renamed later; see `unsplit`).
    struct Written: Equatable {
        let time: String
        let text: String
        let selected: Bool
    }

    static func split(transcript: String, index: Int, speaker: String, time: String, text: String,
                      selection: NSRange, to target: String) -> (transcript: String, lineIndex: Int, written: [Written])? {
        guard target != speaker, !target.isEmpty, let parts = parts(of: text, selection: selection) else { return nil }
        var lines = transcript.components(separatedBy: "\n")
        let pattern = MeetingMerge.linePattern
        var seen = -1
        for (position, line) in lines.enumerated() where line.firstMatch(of: pattern) != nil {
            seen += 1
            guard seen == index else { continue }
            guard line == "**\(speaker)** _\(time)_: \(text)" else { return nil }
            let next = lines[(position + 1)...].lazy.compactMap { $0.firstMatch(of: pattern) }.first
                .map { MeetingMerge.seconds(fromClock: String($0.2)) }
            let start = MeetingMerge.seconds(fromClock: time)
            let starts = times(start: start, next: next, text: text, offsets: parts.map(\.offset))
            let written = zip(parts, starts).enumerated().map { position, item in
                // The first part keeps the stamp exactly as written.
                Written(time: position == 0 ? time : MeetingMerge.clock(item.1), text: item.0.text, selected: item.0.selected)
            }
            lines[position] = written.map { "**\($0.selected ? target : speaker)** _\($0.time)_: \($0.text)" }
                .joined(separator: "\n\n")
            let lineIndex = index + (parts.firstIndex(where: \.selected) ?? 0)
            return (lines.joined(separator: "\n"), lineIndex, written)
        }
        return nil
    }

    /// The transcript with the lines a split wrote (`written`, the first of them line `index` among the transcript
    /// lines) put back together as the original line `time`/`text`. The speakers of those lines may have been renamed
    /// since (the new speaker named, the original one renamed): the line goes back to the speaker who now has the parts
    /// around the mark, or to `speaker` when the whole line was marked. Nil when those lines are not there any more
    /// as written (a stamp or text changed, a line was moved in between or removed).
    static func unsplit(transcript: String, index: Int, written: [Written], speaker: String, time: String,
                        text: String) -> String? {
        guard !written.isEmpty else { return nil }
        var lines = transcript.components(separatedBy: "\n")
        let pattern = MeetingMerge.linePattern
        var seen = -1
        for (position, line) in lines.enumerated() where line.firstMatch(of: pattern) != nil {
            seen += 1
            guard seen == index else { continue }
            // The parts follow each other with one blank line between them, as `split` wrote them.
            let last = position + 2 * (written.count - 1)
            guard last < lines.count else { return nil }
            var owner: String?
            for (number, part) in written.enumerated() {
                let at = position + 2 * number
                if number > 0, !lines[at - 1].isEmpty { return nil }
                guard let match = lines[at].firstMatch(of: pattern), String(match.2) == part.time,
                      String(match.3) == part.text else { return nil }
                if !part.selected, owner == nil { owner = String(match.1) }
            }
            lines.replaceSubrange(position...last, with: ["**\(owner ?? speaker)** _\(time)_: \(text)"])
            return lines.joined(separator: "\n")
        }
        return nil
    }

    /// What a right click on a line offers for `range` (the selection, or an empty range where the click put the
    /// caret): a selection is split out as it is; a caret inside the text splits off the rest of the line. Nil when
    /// there is nothing to split (a mark with no word, or the caret at an edge of the text).
    static func offer(_ range: NSRange, in text: String) -> (range: NSRange, isSelection: Bool)? {
        let length = (text as NSString).length
        guard range.location != NSNotFound, range.location <= length else { return nil }
        var range = range
        if range.length == 0, range.location < length {
            // A caret inside a character (between a letter and its accent) splits before that character.
            range.location = (text as NSString).rangeOfComposedCharacterSequence(at: range.location).location
        }
        let offer = range.length > 0 ? (range: range, isSelection: true)
            : (range: NSRange(location: range.location, length: length - range.location), isSelection: false)
        guard NSMaxRange(offer.range) <= length, let parts = parts(of: text, selection: offer.range) else { return nil }
        // A caret splits only between two parts that both hold words.
        return offer.isSelection || parts.count == 2 ? offer : nil
    }
}
