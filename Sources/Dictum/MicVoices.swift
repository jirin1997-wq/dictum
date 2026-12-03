import Foundation

/// Speaker decisions for the refine pass of the microphone channel that do not come from the clustering itself.
///
/// The case behind it is a phone call with the phone on speaker next to the Mac (2026-12-03, 16:41 and 17:34): both
/// voices reach the Mac microphone and the system channel is silent. The clustering separated the two voices well
/// (user 0.83 to the voice profile, caller 0.21), but every stretch the clustering did not cover went into one shared
/// "Osoba 1", which held the user's lines, the caller's lines and noise (100 lines in the 42 min call). On the Mac
/// microphone the user is 11–17 dB louder than the phone's loudspeaker, so for short stretches the level is a usable cue.
enum MicVoices {
    /// A 0.5 s block above this level counts as sound on the channel.
    static let soundLevel: Float = -50
    /// A channel with at most this many loud blocks carries nothing (a click, a notification sound): the phone calls
    /// measured −88 dB and exactly zero blocks above −50 dB. A count, not a share of the meeting: one 15 s question of
    /// the other side in a 60 min presentation is 30 blocks, and a share of 0.5 % (36 blocks) took it for silence.
    static let silentBlocks = 2
    /// A stretch the clustering did not cover joins the cluster its own voice is this close to. Measured: a 4 s caller
    /// stretch had 0.78 to the caller's cluster; different people stayed below 0.25 in both calls.
    static let nearestSimilarity: Float = 0.5
    /// A stretch of the user's own cluster whose voice missed the profile (0.55) still stays "Já" from this similarity on,
    /// when its voice is also closest to the user's cluster. Kept above 0.42, the similarity of a colleague's voice to
    /// the user's seen in saved meetings, so a colleague the clustering merged with the user is still told apart.
    static let mineFloor: Float = 0.45
    /// Two voices need at least this difference in level for the level to tell them apart.
    static let levelSeparation: Float = 6
    /// A stretch closer to one voice's level by less than this is undecided and keeps the previous speaker.
    static let levelMargin: Float = 3
    /// A stretch without speech this far below the quietest voice is noise, not a line.
    static let noiseMargin: Float = 6

    /// True when the channel has (almost) no sound at all: a phone call or a meeting in the room, not a call on this Mac.
    static func isSilent(_ samples: [Float]) -> Bool {
        loudBlocks(samples, upTo: silentBlocks + 1) <= silentBlocks
    }

    /// 0.5 s blocks of the channel above `soundLevel`, counted up to `limit` (the count stops there).
    static func loudBlocks(_ samples: [Float], upTo limit: Int = .max) -> Int {
        let block = 8_000
        var loud = 0
        for index in 0..<(samples.count / block) where loud < limit {
            if BleedGate.decibels(samples[(index * block)..<((index + 1) * block)]) > soundLevel { loud += 1 }
        }
        return loud
    }

    /// The level of the speech in a stretch: the median of its 100 ms frames above `soundLevel`, nil when none is.
    /// Pauses inside the stretch do not pull it down.
    static func speechLevel(_ samples: ArraySlice<Float>) -> Float? {
        let frame = 1_600
        var levels: [Float] = []
        var start = samples.startIndex
        while start + frame <= samples.endIndex {
            let level = BleedGate.decibels(samples[start..<(start + frame)])
            if level > soundLevel { levels.append(level) }
            start += frame
        }
        return median(levels)
    }

    /// The typical speech level of every cluster: the median over its turns' speech levels.
    static func clusterLevels(_ samples: [Float], turns: [SpeakerDiarizer.Turn]) -> [String: Float] {
        var perCluster: [String: [Float]] = [:]
        for turn in turns {
            let start = max(0, min(samples.count, Int(turn.start * 16_000)))
            let end = max(start, min(samples.count, Int(turn.end * 16_000)))
            if let level = speechLevel(samples[start..<end]) { perCluster[turn.speaker, default: []].append(level) }
        }
        return perCluster.compactMapValues { median($0) }
    }

    /// The cluster whose voice is closest to `own`, leaving out `excluding` (the loudspeakers).
    static func nearestCluster(_ own: [Float], in embeddings: [String: [Float]],
                               excluding: Set<String> = []) -> (cluster: String, similarity: Float)? {
        embeddings
            .filter { !excluding.contains($0.key) }
            .map { (cluster: $0.key, similarity: cosine($0.value, own)) }
            .max { $0.similarity < $1.similarity || ($0.similarity == $1.similarity && $0.cluster > $1.cluster) }
    }

    /// A stretch of the user's cluster whose voice fell short of the profile is still the user's when its voice is
    /// closest to that cluster and not far from the profile. Otherwise it is another person in the cluster.
    static func staysMine(own: [Float], similarity: Float, cluster: String, embeddings: [String: [Float]],
                          excluding: Set<String> = []) -> Bool {
        guard similarity >= mineFloor else { return false }
        return nearestCluster(own, in: embeddings, excluding: excluding)?.cluster == cluster
    }

    enum Side: Equatable {
        case me, other, previous
    }

    /// Which voice a short stretch is by its level alone: the one whose typical level it is closer to. Nil when the two
    /// voices are too close in level to tell; `.previous` when the stretch sits about halfway between them.
    static func sideByLevel(_ level: Float, me: Float, other: Float) -> Side? {
        guard abs(me - other) >= levelSeparation else { return nil }
        let toMe = abs(level - me), toOther = abs(level - other)
        if abs(toMe - toOther) < levelMargin { return .previous }
        return toMe < toOther ? .me : .other
    }

    /// Voices count for the level rule only when they spoke this close (seconds) to the stretch. In the 17:34 call a
    /// third voice (S3, −47 dB) spoke only in its last four minutes; the quiet stretches of the first 38 minutes are
    /// the caller's (the only other voice then), not S3's.
    static let levelNeighbourhood: Double = 120

    enum LevelPick: Equatable {
        /// The user at the Mac.
        case me
        /// This cluster's voice.
        case cluster(String)
        /// About halfway between the user and the one other voice: the previous speaker goes on.
        case previous
        /// Several other voices around and the level fits none of them clearly: a person of its own ("?").
        case unknown
    }

    /// Which voice a stretch too short for a voice of its own is, by its level. Only the user and the voices that spoke
    /// within `levelNeighbourhood` of the stretch are candidates. With one other voice there (a phone call) it is the
    /// nearer of the two (`sideByLevel`). With several (a room) the nearest only when it is within `levelMargin` of that
    /// voice's level and clearly nearer than the next one; otherwise `.unknown`, so the stretch is not blindly given to
    /// whoever spoke most. Nil when the level cannot tell (no other voice around, or the two are too close in level).
    static func pickByLevel(_ level: Float, from start: Double, to end: Double, me: String?, turns: [SpeakerDiarizer.Turn],
                            levels: [String: Float], excluding: Set<String> = []) -> LevelPick? {
        guard let me, let meLevel = levels[me] else { return nil }
        let around = Set(turns.filter { $0.end >= start - levelNeighbourhood && $0.start <= end + levelNeighbourhood }.map(\.speaker))
        let others = around.filter { $0 != me && !excluding.contains($0) && levels[$0] != nil }.sorted()
        if others.count == 1, let other = others.first, let otherLevel = levels[other] {
            switch sideByLevel(level, me: meLevel, other: otherLevel) {
            case .me?: return .me
            case .other?: return .cluster(other)
            case .previous?: return .previous
            case nil: return nil
            }
        }
        guard others.count > 1 else { return nil }
        var ranked: [(key: String, distance: Float)] = []
        for key in [me] + others {
            if let voiceLevel = levels[key] { ranked.append((key: key, distance: abs(voiceLevel - level))) }
        }
        ranked.sort { $0.distance < $1.distance || ($0.distance == $1.distance && $0.key < $1.key) }
        guard let nearest = ranked.first, nearest.distance <= levelMargin,
              ranked.count < 2 || ranked[1].distance - nearest.distance >= levelMargin else { return .unknown }
        return nearest.key == me ? .me : .cluster(nearest.key)
    }

    /// A stretch in which the diarizer found no speech is noise when it is also well below the quietest voice.
    static func isNoise(level: Float?, quietest: Float?) -> Bool {
        guard let quietest else { return false }
        guard let level else { return true }
        return level < quietest - noiseMargin
    }

    static func median(_ values: [Float]) -> Float? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }
}
