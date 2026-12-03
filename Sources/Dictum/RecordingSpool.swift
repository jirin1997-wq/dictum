import Darwin
import Foundation

/// Crash-safe audio of a running recording. Every few seconds the new samples of each source are appended as raw
/// 16-bit PCM to `<base>.mic.part` and `<base>.system.part` next to the transcript, so a crash or a kill loses at most
/// the last chunk instead of the whole meeting: on 2026-12-03 a 25 min recording was lost when the app died, because the
/// audio lived only in memory and was written at stop. At stop the parts become the usual `<base>.wav`, byte for byte
/// the file `AudioFile.write` makes from the same samples; a part left over after a crash becomes it at the next launch.
///
/// Two files instead of one interleaved stream: the two sources arrive at their own pace (the system stream lags and
/// is padded with silence), so their samples cannot be paired while recording. Keeping the audio on disk also means
/// a long meeting no longer holds 350 MB per channel in memory.
///
/// While a spool is open it holds an advisory lock (`flock`) on both parts. The crash recovery skips locked parts, so
/// a second Dictum process (a debug build, `swift run`) never assembles and deletes the parts of a recording that is
/// still running. The kernel drops the lock when the owner crashes or is killed, so real leftovers are still found.
final class RecordingSpool: @unchecked Sendable {
    let transcript: URL
    /// File writes run here, off the main thread.
    private let queue = DispatchQueue(label: "dictum.spool", qos: .utility)
    private var micHandle: FileHandle?
    private var systemHandle: FileHandle?
    /// End of the last complete write in each part. A failed write is cut back to it, so a partial write can never
    /// shift the later samples of that channel by a byte.
    private var micOffset: UInt64 = 0
    private var systemOffset: UInt64 = 0
    /// Samples (16-bit PCM) that could not be written yet. They are retried before the next chunk, so a passing write
    /// error (an I/O hiccup, a full disk that got space again) loses nothing and both parts keep one timeline.
    /// While writes fail this is the recording's in-memory copy, half the size of the old float arrays.
    private var micBacklog = Data()
    private var systemBacklog = Data()
    private let lock = NSLock()
    private var failure: String?
    private var failing = false
    private var micFrames = 0
    private var systemFrames = 0
    private var unwritten = 0
    /// Held audio last logged, in 5 min steps (spool queue only).
    private var loggedBacklog = 0

    /// Opens (or continues) the part files of `transcript` and locks them. Throws when they cannot be created or another
    /// process holds them; the recording then keeps its audio in memory as before.
    init(transcript: URL) throws {
        self.transcript = transcript
        let parts = Self.partURLs(for: transcript)
        let manager = FileManager.default
        for url in [parts.mic, parts.system] where !manager.fileExists(atPath: url.path) {
            guard manager.createFile(atPath: url.path, contents: nil) else {
                throw NSError(domain: "Dictum", code: 20, userInfo: [NSLocalizedDescriptionKey: "nelze vytvořit \(url.lastPathComponent)"])
            }
        }
        let mic = try FileHandle(forWritingTo: parts.mic)
        let system = try FileHandle(forWritingTo: parts.system)
        guard flock(mic.fileDescriptor, LOCK_EX | LOCK_NB) == 0, flock(system.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            try? mic.close()
            try? system.close()
            throw NSError(domain: "Dictum", code: 22, userInfo: [NSLocalizedDescriptionKey: "části zvuku \(transcript.lastPathComponent) používá jiný proces"])
        }
        micOffset = try mic.seekToEnd()
        systemOffset = try system.seekToEnd()
        micHandle = mic
        systemHandle = system
    }

    /// `<base>.mic.part` and `<base>.system.part` next to the transcript `<base>.md`.
    static func partURLs(for transcript: URL) -> (mic: URL, system: URL) {
        let folder = transcript.deletingLastPathComponent()
        let base = transcript.deletingPathExtension().lastPathComponent
        return (folder.appendingPathComponent(base + micSuffix), folder.appendingPathComponent(base + systemSuffix))
    }

    static let micSuffix = ".mic.part"
    static let systemSuffix = ".system.part"

    /// Appends new samples of both sources. Returns at once; the write happens on the spool's queue. The kernel keeps
    /// written bytes when the app crashes, so no flush to the disk is needed for that.
    func append(mic: [Float], system: [Float]) {
        guard !mic.isEmpty || !system.isEmpty else { return }
        queue.async { [self] in
            micBacklog.append(AudioFile.pcm16(mic))
            systemBacklog.append(AudioFile.pcm16(system))
            writeBacklog()
        }
    }

    /// Writes what waits in the backlogs. On the spool's queue only.
    private func writeBacklog() {
        let micError = Self.write(&micBacklog, to: micHandle, offset: &micOffset)
        let systemError = Self.write(&systemBacklog, to: systemHandle, offset: &systemOffset)
        let error = micError ?? systemError
        let pending = (micBacklog.count + systemBacklog.count) / 2
        lock.lock()
        micFrames = Int(micOffset / 2)
        systemFrames = Int(systemOffset / 2)
        let wasFailing = failing
        failing = error != nil
        if let error, failure == nil { failure = error }
        lock.unlock()
        if let error, !wasFailing {
            Diagnostics.log("zvuk", "zápis průběžného zvuku selhal, zvuk držím v paměti a zkusím znovu: \(error)")
        } else if error == nil, wasFailing {
            Diagnostics.log("zvuk", "zápis průběžného zvuku zase funguje, nic se neztratilo")
        } else if error != nil, pending / (16_000 * 60 * 5) > loggedBacklog {
            // Every 5 min of held audio, so a lasting failure is visible in the log.
            loggedBacklog = pending / (16_000 * 60 * 5)
            Diagnostics.log("zvuk", "zápis průběžného zvuku stále selhává, v paměti \(pending / 16_000 / 60) min zvuku")
        }
        if error == nil { loggedBacklog = 0 }
    }

    /// Writes `backlog` at `offset` and empties it; on an error cuts the file back to `offset` and keeps the backlog.
    private static func write(_ backlog: inout Data, to handle: FileHandle?, offset: inout UInt64) -> String? {
        guard let handle, !backlog.isEmpty else { return nil }
        do {
            try handle.write(contentsOf: backlog)
            offset += UInt64(backlog.count)
            backlog.removeAll()
            return nil
        } catch {
            // Back to the last whole write (also moves the file pointer there), so the retry continues sample-aligned.
            try? handle.truncate(atOffset: offset)
            return error.localizedDescription
        }
    }

    /// Samples written so far per source, the first write error, whether writes fail right now, and the samples that
    /// could not be written by the time the spool closed (lost).
    var status: (mic: Int, system: Int, failure: String?, failing: Bool, unwritten: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (micFrames, systemFrames, failure, failing, unwritten)
    }

    /// Waits for the pending writes, tries the backlog once more, and closes the files (which drops the lock). Call
    /// before `finalize`.
    func close() {
        queue.sync {
            writeBacklog()
            let left = (micBacklog.count + systemBacklog.count) / 2
            if left > 0 {
                Diagnostics.log("zvuk", String(format: "průběžný zvuk nešel zapsat, ztraceno %.0f s", Double(left) / 16_000))
                lock.lock()
                unwritten = left
                lock.unlock()
            }
            micBacklog = Data()
            systemBacklog = Data()
            try? micHandle?.close()
            try? systemHandle?.close()
            micHandle = nil
            systemHandle = nil
        }
    }

    // MARK: - Assembling the WAV

    /// Turns the parts of `transcript` into `<base>.wav` (same layout as `AudioFile.write`: left = microphone,
    /// right = system audio, the shorter source padded with silence) and removes the parts. Streams in one-second
    /// blocks, so even a long meeting needs little memory. Returns the frames written; 0 (and no file) when the parts
    /// hold no audio, like `AudioFile.write` with empty input.
    ///
    /// The parts are removed only once the WAV is in place. When anything fails (a part that cannot be read, a full
    /// disk), only the temporary file goes and the parts stay for the next launch to try again.
    @discardableResult
    static func finalize(transcript: URL) throws -> Int {
        let parts = partURLs(for: transcript)
        let manager = FileManager.default
        let micFrames = fileSize(parts.mic) / 2
        let systemFrames = fileSize(parts.system) / 2
        let frames = max(micFrames, systemFrames)
        guard frames > 0 else {
            try? manager.removeItem(at: parts.mic)
            try? manager.removeItem(at: parts.system)
            return 0
        }

        let target = Notetaker.audioURL(for: transcript)
        let temporary = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".tmp")
        do {
            try assemble(parts: parts, micFrames: micFrames, systemFrames: systemFrames, into: temporary)
            if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
            try manager.moveItem(at: temporary, to: target)
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
        try? manager.removeItem(at: parts.mic)
        try? manager.removeItem(at: parts.system)
        return frames
    }

    private static func assemble(parts: (mic: URL, system: URL), micFrames: Int, systemFrames: Int, into temporary: URL) throws {
        let manager = FileManager.default
        let frames = max(micFrames, systemFrames)
        if manager.fileExists(atPath: temporary.path) { try manager.removeItem(at: temporary) }
        guard manager.createFile(atPath: temporary.path, contents: AudioFile.header(dataBytes: frames * 4)) else {
            throw NSError(domain: "Dictum", code: 21, userInfo: [NSLocalizedDescriptionKey: "nelze vytvořit \(temporary.lastPathComponent)"])
        }
        let output = try FileHandle(forWritingTo: temporary)
        // A part with audio that cannot be opened is an error, not silence: the parts must stay for another try.
        let micInput = micFrames > 0 ? try FileHandle(forReadingFrom: parts.mic) : nil
        let systemInput = systemFrames > 0 ? try FileHandle(forReadingFrom: parts.system) : nil
        defer {
            try? output.close()
            try? micInput?.close()
            try? systemInput?.close()
        }
        _ = try output.seekToEnd()
        func read(_ input: FileHandle?, frames available: Int, done: Int, count: Int) throws -> Data {
            let wanted = max(0, min(count, available - done)) * 2
            guard wanted > 0, let input else { return Data() }
            let data = try input.read(upToCount: wanted) ?? Data()
            guard data.count == wanted else {
                throw NSError(domain: "Dictum", code: 23, userInfo: [NSLocalizedDescriptionKey: "část zvuku je kratší, než udává její velikost"])
            }
            return data
        }
        let block = 16_000
        var done = 0
        while done < frames {
            let count = min(block, frames - done)
            let mic = try read(micInput, frames: micFrames, done: done, count: count)
            let system = try read(systemInput, frames: systemFrames, done: done, count: count)
            var interleaved = Data(count: count * 4)
            interleaved.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                mic.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
                    system.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                        // Byte copies keep the little-endian samples as they are; the end of the shorter source stays
                        // zero (silence).
                        for frame in 0..<count {
                            if frame * 2 + 1 < left.count {
                                out[frame * 4] = left[frame * 2]
                                out[frame * 4 + 1] = left[frame * 2 + 1]
                            }
                            if frame * 2 + 1 < right.count {
                                out[frame * 4 + 2] = right[frame * 2]
                                out[frame * 4 + 3] = right[frame * 2 + 1]
                            }
                        }
                    }
                }
            }
            try output.write(contentsOf: interleaved)
            done += count
        }
        try output.synchronize()
    }

    private static func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    // MARK: - After a crash

    /// Locks the parts of `transcript` for this caller. Nil when another open spool (in this or another process) holds
    /// them: that recording is still running. The lock lasts until the returned handles are closed.
    private static func claim(_ transcript: URL) -> [FileHandle]? {
        let parts = partURLs(for: transcript)
        var handles: [FileHandle] = []
        for url in [parts.mic, parts.system] where FileManager.default.fileExists(atPath: url.path) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                try? handle.close()
                handles.forEach { try? $0.close() }
                return nil
            }
            handles.append(handle)
        }
        return handles
    }

    /// Transcripts in `folder` whose recording did not end normally: a part file is still next to them and no running
    /// recording holds it.
    static func leftovers(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var bases = Set<String>()
        for name in names {
            for suffix in [micSuffix, systemSuffix] where name.hasSuffix(suffix) {
                bases.insert(String(name.dropLast(suffix.count)))
            }
        }
        return bases.sorted().map { folder.appendingPathComponent($0 + ".md") }.filter { transcript in
            guard let handles = claim(transcript) else { return false }
            handles.forEach { try? $0.close() }
            return true
        }
    }

    /// Note at the top of a transcript whose recording was saved after a crash.
    static let recoveredNote = "Nahrávka obnovena po pádu aplikace."

    /// The transcript of a recovered recording: the live transcript as it was written, with the note under its heading;
    /// a heading and the note alone when there was none. The note is bold, so the meeting is listed (a transcript needs
    /// "**"), and it is no transcript line, so no speaker comes from it. The refine pass rewrites the file anyway.
    static func recoveredTranscript(existing: String?, title: String?, start: Date) -> String {
        let note = "**\(recoveredNote)**"
        if let existing, !existing.isEmpty {
            guard !existing.contains(recoveredNote) else { return existing }
            let lines = existing.components(separatedBy: "\n")
            guard let first = lines.first, first.hasPrefix("# ") else { return note + "\n\n" + existing }
            let rest = lines.dropFirst().drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }
            return ([first, "", note, ""] + rest).joined(separator: "\n")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "cs_CZ")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "# \(title ?? "Schůzka") · \(formatter.string(from: start))\n\n\(note)\n"
    }

    enum Recovery: Equatable {
        /// The WAV was assembled from the parts: this many frames.
        case assembled(Int)
        /// A WAV of another recording had the same name (two starts in one minute before names got seconds): the parts
        /// became a meeting of their own, this transcript, with this many frames.
        case assembledAs(URL, Int)
        /// The WAV was already complete (the app died after assembling it); only the parts were removed.
        case alreadySaved
        /// The parts held no audio.
        case empty
        /// A running recording holds the parts: nothing was touched.
        case inUse
    }

    /// Saves the recording of `transcript` that a crash cut short: its parts become the WAV (unless a complete WAV is
    /// already there), and the transcript gets the note. Heavy file work: call off the main thread.
    static func recover(_ transcript: URL, start: Date) throws -> Recovery {
        guard let held = claim(transcript) else { return .inUse }
        defer { held.forEach { try? $0.close() } }
        let manager = FileManager.default
        let audio = Notetaker.audioURL(for: transcript)
        let parts = partURLs(for: transcript)
        var saved = transcript
        var savedStart = start
        let outcome: Recovery
        if manager.fileExists(atPath: audio.path) {
            // `finalize` moves the finished file into place before it removes the parts, so a WAV that holds all of the
            // parts' audio is that file. A shorter one is another recording that had the same name.
            let wavFrames = max(0, fileSize(audio) - 44) / 4
            if wavFrames >= max(fileSize(parts.mic), fileSize(parts.system)) / 2 {
                try? manager.removeItem(at: parts.mic)
                try? manager.removeItem(at: parts.system)
                outcome = .alreadySaved
            } else {
                let created = (try? manager.attributesOfItem(atPath: parts.mic.path))?[.creationDate] as? Date ?? start
                let other = Notetaker.freeOutputURL(in: transcript.deletingLastPathComponent(), startedAt: created,
                                                    title: MeetingTitles.fileTitle(of: transcript), withSeconds: true)
                let moved = partURLs(for: other)
                try manager.moveItem(at: parts.mic, to: moved.mic)
                try manager.moveItem(at: parts.system, to: moved.system)
                let frames = try finalize(transcript: other)
                saved = other
                savedStart = created
                outcome = frames > 0 ? .assembledAs(other, frames) : .empty
            }
        } else {
            let frames = try finalize(transcript: transcript)
            outcome = frames > 0 ? .assembled(frames) : .empty
        }
        if outcome != .empty {
            let existing = saved == transcript ? try? String(contentsOf: saved, encoding: .utf8) : nil
            let text = recoveredTranscript(existing: existing, title: MeetingTitles.fileTitle(of: saved), start: savedStart)
            if text != existing { try text.write(to: saved, atomically: true, encoding: .utf8) }
        }
        return outcome
    }
}
