import CoreML
import Foundation
import WhisperKit

/// Local Whisper transcription. Model downloads once, then runs fully offline.
actor Transcriber {
    private var pipe: WhisperKit?
    /// Chosen in Settings → Model. Applies on next app start.
    static let defaultModel = "openai_whisper-large-v3-v20240930_turbo"
    static let modelOptions: [(name: String, title: String)] = [
        ("openai_whisper-large-v3-v20240930_turbo", "Nejpřesnější (1,5 GB)"),
        ("openai_whisper-large-v3-v20240930_turbo_632MB", "Vyvážený (632 MB, kvantizovaný)"),
        ("openai_whisper-small_216MB", "Rychlý (216 MB)")
    ]

    private var modelName: String {
        UserDefaults.standard.string(forKey: "whisperModel") ?? Self.defaultModel
    }

    /// Downloads the model once (with progress and retries), then loads it from disk.
    func load(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard pipe == nil else { return }
        var lastError: Error?
        for attempt in 1...4 {
            do {
                // A model already on disk loads straight away: WhisperKit.download lists the Hugging Face repository
                // first, every time (about 3.4 s of waiting on the network at each launch, and a request from an app that
                // works offline). Should that copy fail to load, the next attempt downloads.
                let local = attempt == 1 ? Self.localModelFolder(modelName) : nil
                let folder: URL
                if let local {
                    folder = local
                } else {
                    folder = try await WhisperKit.download(
                        variant: modelName,
                        progressCallback: { p in progress(p.fractionCompleted) }
                    )
                }
                pipe = try await WhisperKit(WhisperKitConfig(model: modelName, modelFolder: folder.path, download: false))
                return
            } catch {
                lastError = error
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 5_000_000_000)
            }
        }
        throw lastError ?? NSError(domain: "Dictum", code: 2, userInfo: [NSLocalizedDescriptionKey: L10n.t("Načtení modelu selhalo")])
    }

    /// The loaded model and where its parts run, for the "[model]" log line; nil before it is loaded.
    func loadedDescription() -> String? {
        guard let pipe else { return nil }
        let compute = pipe.modelCompute
        return "model=\(modelName) mel=\(Self.computeLabel(compute.melCompute)) "
            + "enkodér=\(Self.computeLabel(compute.audioEncoderCompute)) dekodér=\(Self.computeLabel(compute.textDecoderCompute))"
    }

    /// Short name of Core ML compute units for the log. Pure, for the self-test.
    static func computeLabel(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuOnly: return "CPU"
        case .cpuAndGPU: return "CPU+GPU"
        case .cpuAndNeuralEngine: return "CPU+ANE"
        case .all: return "vše"
        @unknown default: return "?"
        }
    }

    /// Where WhisperKit.download keeps `variant` (~/Documents/huggingface/models/argmaxinc/whisperkit-coreml/<variant>),
    /// when every part of the model is there. Nil otherwise.
    static func localModelFolder(_ variant: String, base: URL? = nil) -> URL? {
        let root = base ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml", isDirectory: true)
        let folder = root.appendingPathComponent(variant, isDirectory: true)
        let parts = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc", "config.json"]
        return parts.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) ? folder : nil
    }

    /// Transcribes 16 kHz mono samples with the language chosen in Settings (dictation path).
    /// Text and recognition confidence in percent (exp of the mean log-probability), nil for no speech.
    func transcribeScored(_ samples: [Float]) async throws -> (text: String, confidence: Double?) {
        var result = try await transcribeSmart(samples)
        var text = Self.joined(result.segments)
        // The learned words go to Whisper as a comma list ("KW, Promo, Pay2Park"). Sometimes Whisper continues
        // that list instead of writing the speech, and loops ("Pay2Park, Pay2Park, …"; 100+ dictations dropped
        // on 20. and 23. 11. 2026). Such a result is decoded once more without the list.
        // A short echo of the list ("Thank, Pay, Pay.", "PY, Pay, KW, Park, Pl.", seen 2026-12-02) does not loop but is
        // the list too: decoded again without it, and when that is no speech either, nothing is pasted.
        let echo = LearnedVocabulary.isPromptEcho(text, prompt: LearnedVocabulary.promptWords())
        if RuleSummarizer.isLooping(text) || echo {
            let plain = try await transcribeSmart(samples, prompt: false)
            let plainText = Self.joined(plain.segments)
            // Without the list Whisper cannot echo it: a result of prompt words ("Black Friday") is then really said.
            // Empty or only "Thank you" means there was no speech.
            let fixed = !RuleSummarizer.isLooping(plainText) && !LearnedVocabulary.isOnlyStockWords(plainText)
            Diagnostics.log("diktát", "\(echo ? "ozvěna" : "smyčka") nápovědy slovníku, bez ní \(fixed ? "v pořádku" : "taky šum"), znaků \(plainText.count)")
            if fixed {
                result = plain
                text = plainText
            } else if echo {
                return (text: "", confidence: nil)
            }
        }
        guard !result.segments.isEmpty else { return (text: text, confidence: nil) }
        return (text: text, confidence: exp(Self.confidence(result.segments)) * 100)
    }

    private static func joined(_ segments: [Segment]) -> String {
        segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        let result = try await transcribeSmart(samples)
        return result.segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One timed piece of a transcript, in seconds from the start of the audio that was passed in.
    struct Segment: Sendable {
        let start: Double
        let end: Double
        let text: String
        /// Whisper's own confidence in this piece (average log-probability; near 0 is confident).
        let avgLogprob: Double
        let tokenCount: Int
    }

    typealias Transcript = (segments: [Segment], language: String?)

    // MARK: - Language choice

    /// Languages expected in the user's speech. Another detected language is treated as a mistake.
    static let expectedLanguages: Set<String> = ["cs", "en", "de"]
    /// Used until the app has heard enough to know what is being spoken.
    static let primaryLanguage = "cs"
    /// Languages Whisper confuses with Czech on short pieces.
    static let czechRelatives: Set<String> = ["sk", "pl", "sl", "hr"]
    /// Below this confidence an auto-detected result is checked against the usual language.
    static let doubtfulLogprob = -0.6

    /// Languages of the last accepted results, newest last. The most frequent one is the fallback.
    private var recentLanguages: [String] = []

    private var usualLanguage: String {
        let counts = Dictionary(grouping: recentLanguages, by: { $0 }).mapValues(\.count)
        return counts.max { $0.value < $1.value }?.key ?? Self.primaryLanguage
    }

    /// Transcribes with the language from Settings. In "auto" Whisper detects the language of each piece,
    /// so Czech and English can alternate. On short pieces the detection is often wrong and the piece then
    /// comes out empty or garbled. So a result that is empty, unsure, or in an unexpected language is
    /// decoded once more in the language spoken most recently, and the more confident result wins.
    ///
    /// `meetingLanguage`: the language of the whole meeting, when it is clear (`MeetingLanguage`). A piece detected
    /// as another language is then decoded again in the meeting's language, and that result wins unless it is
    /// clearly less likely: a short Czech reply is no longer written as English, real English stays.
    func transcribeSmart(_ samples: [Float], prompt: Bool = true, meetingLanguage: String? = nil) async throws -> Transcript {
        let chosen = UserDefaults.standard.string(forKey: "transcriptionLanguage") ?? "auto"
        guard chosen == "auto" else {
            return try await transcribeSegments(samples, language: chosen, prompt: prompt)
        }

        let first = try await transcribeSegments(samples, language: nil, prompt: prompt)
        if let meetingLanguage, first.language != meetingLanguage {
            let second = try await transcribeSegments(samples, language: meetingLanguage, prompt: prompt)
            // A language nobody speaks here (or a relative of Czech) is wrong whatever its score: the meeting's decode wins
            // unless it is empty. Otherwise the scores decide, so real English stays.
            let unexpected = first.language.map { !Self.expectedLanguages.contains($0) || Self.czechRelatives.contains($0) } ?? true
            let wins = first.segments.isEmpty || (unexpected && !second.segments.isEmpty) || MeetingLanguage.prefersMeetingLanguage(
                auto: Self.confidence(first.segments), meeting: Self.confidence(second.segments), meetingEmpty: second.segments.isEmpty)
            if ProcessInfo.processInfo.environment["DICTUM_EVAL"] != nil {
                print(String(format: "EVAL-BIAS auto=%@ %.2f %@=%.2f -> %@", first.language ?? "?", Self.confidence(first.segments),
                             meetingLanguage, Self.confidence(second.segments), wins ? meetingLanguage : (first.language ?? "?")))
            }
            return wins ? (segments: second.segments, language: meetingLanguage) : first
        }
        // Czech is often detected as Slovak (or Polish). Decoding it again in the last used language, often
        // English, translated a Czech speaker into English. A close relative of Czech is decoded as Czech.
        let fallback = Self.czechRelatives.contains(first.language ?? "") ? "cs" : (meetingLanguage ?? usualLanguage)
        let unexpected = first.language.map { !Self.expectedLanguages.contains($0) } ?? true
        let doubtful = first.segments.isEmpty || Self.confidence(first.segments) < Self.doubtfulLogprob

        if ProcessInfo.processInfo.environment["DICTUM_EVAL"] != nil {
            print(String(format: "EVAL-DETECT lang=%@ segments=%d conf=%.2f fallback=%@",
                         first.language ?? "?", first.segments.count, Self.confidence(first.segments), fallback))
        }
        var best = first
        if (unexpected || doubtful), first.language != fallback {
            let second = try await transcribeSegments(samples, language: fallback, prompt: prompt)
            if unexpected || Self.confidence(second.segments) > Self.confidence(first.segments) {
                best = (segments: second.segments, language: fallback)
            }
        }
        // Only pieces of 3+ words teach the usual language: short English hallucinations of a Czech meeting
        // ("Yeah.", "Thank you.") turned the fallback to English.
        let words = best.segments.map(\.text).joined(separator: " ").split(separator: " ").count
        if words >= 3, let language = best.language {
            recentLanguages.append(language)
            if recentLanguages.count > 12 { recentLanguages.removeFirst() }
        }
        return best
    }

    /// Length-weighted confidence of a result. Empty results rank lowest.
    static func confidence(_ segments: [Segment]) -> Double {
        let weight = segments.reduce(0) { $0 + Double($1.text.count) }
        guard weight > 0 else { return -100 }
        return segments.reduce(0) { $0 + $1.avgLogprob * Double($1.text.count) } / weight
    }

    // MARK: - Decoding

    /// Transcribes and reports the language Whisper used. `language` nil = auto-detect.
    func transcribeDetailed(_ samples: [Float], language: String?) async throws -> (text: String, language: String?) {
        let result = try await transcribeSegments(samples, language: language)
        let text = result.segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return (text: text, language: result.language)
    }

    /// Transcribes into timed segments. `language` nil = auto-detect.
    /// `prompt`: pass the learned names and jargon to Whisper. On for dictation; off for meetings, where the
    /// prompt pulled speakers of another language towards Czech (measured 2026-11-18: 3.7 % → 8.3 % errors).
    func transcribeSegments(_ samples: [Float], language: String?, prompt: Bool = true) async throws -> Transcript {
        guard let pipe else { throw NSError(domain: "Dictum", code: 1, userInfo: [NSLocalizedDescriptionKey: L10n.t("Model není načten")]) }
        // Quality settings: repetition and silence guards, and at most two retries with a little randomness.
        // The first-token check is off on purpose. Audio that starts in the middle of a word makes the
        // first token unsure, the check then rejects a correct result, and the retries climb to full
        // randomness, which returns nonsense or nothing. Measured with the evaluation harness (Eval.swift).
        var options = DecodingOptions(
            language: language,
            temperature: 0.0,
            temperatureFallbackCount: 2,
            detectLanguage: language == nil,
            compressionRatioThreshold: 2.4,
            logProbThreshold: -1.0,
            firstTokenLogProbThreshold: nil,
            noSpeechThreshold: 0.6
        )
        // At most as many tokens as the clip can hold: a 0.3 s silent dictation decoded 224 tokens of a looping name, times
        // the fallbacks, for 12-17 s (2026-12-09). Speech stays far below 15 tokens a second.
        options.sampleLength = Self.sampleLength(seconds: Double(samples.count) / 16_000, limit: options.sampleLength)
        // Learned vocabulary as a decoder prompt: names and jargon the user says often.
        let words = prompt && ProcessInfo.processInfo.environment["DICTUM_EVAL_NO_PROMPT"] == nil ? LearnedVocabulary.promptWords() : []
        if !words.isEmpty, let tokenizer = pipe.tokenizer {
            options.promptTokens = Array(tokenizer.encode(text: words.joined(separator: ", ")).prefix(48))
        }
        let results = try await pipe.transcribe(audioArray: Self.padded(samples), decodeOptions: options)
        let segments = results.flatMap { $0.segments }.compactMap { segment -> Segment? in
            let text = Self.stripSpecialTokens(segment.text)
            guard !text.isEmpty else { return nil }
            return Segment(
                start: Double(segment.start),
                end: Double(segment.end),
                text: text,
                avgLogprob: Double(segment.avgLogprob),
                tokenCount: segment.tokens.count
            )
        }
        return (segments: segments, language: results.first?.language)
    }

    /// Most tokens Whisper may sample for a clip of `seconds`: 24 plus 15 a second, never above `limit` (WhisperKit's
    /// 224 per 30 s window). Pure, for the self-test.
    static func sampleLength(seconds: Double, limit: Int) -> Int {
        min(limit, 24 + Int(max(0, seconds) * 15))
    }

    /// Evaluation tool: decodes the same audio with several option sets, to find which setting loses text.
    func probe(_ samples: [Float], language: String?) async -> [String] {
        guard let pipe else { return ["model not loaded"] }
        var variants: [(String, DecodingOptions)] = []
        variants.append(("current", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 5,
            detectLanguage: language == nil, compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: 0.6)))
        variants.append(("no thresholds", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 5,
            detectLanguage: language == nil, compressionRatioThreshold: nil, logProbThreshold: nil, noSpeechThreshold: nil)))
        variants.append(("no noSpeech", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 5,
            detectLanguage: language == nil, compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: nil)))
        variants.append(("without timestamps", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 5,
            detectLanguage: language == nil, withoutTimestamps: true, compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: 0.6)))
        let words = LearnedVocabulary.promptWords()
        var lines: [String] = ["prompt words (\(words.count)): \(words.joined(separator: ", "))"]
        if !words.isEmpty, let tokenizer = pipe.tokenizer {
            var prompted = variants[0].1
            prompted.promptTokens = Array(tokenizer.encode(text: words.joined(separator: ", ")).prefix(48))
            variants.append(("current + vocabulary prompt (\(prompted.promptTokens?.count ?? 0) tokens)", prompted))
            var filtered = prompted
            filtered.promptTokens = prompted.promptTokens?.filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            variants.append(("prompt without special tokens (\(filtered.promptTokens?.count ?? 0) tokens)", filtered))
        }
        variants.append(("no first-token check", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 5,
            detectLanguage: language == nil, compressionRatioThreshold: 2.4, logProbThreshold: -1.0,
            firstTokenLogProbThreshold: nil, noSpeechThreshold: 0.6)))
        variants.append(("greedy only (no fallback)", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 0,
            detectLanguage: language == nil, compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: 0.6)))
        variants.append(("no first-token check + 2 fallbacks", DecodingOptions(language: language, temperature: 0, temperatureFallbackCount: 2,
            detectLanguage: language == nil, compressionRatioThreshold: 2.4, logProbThreshold: -1.0,
            firstTokenLogProbThreshold: nil, noSpeechThreshold: 0.6)))
        if ProcessInfo.processInfo.environment["DICTUM_EVAL_REPEAT"] != nil {
            // Same options eight times: shows whether the decoder itself is unstable.
            variants = (1...8).map { ("repeat \($0)", variants[0].1) }
        }
        for (name, options) in variants {
            let results = (try? await pipe.transcribe(audioArray: Self.padded(samples), decodeOptions: options)) ?? []
            let segments = results.flatMap { $0.segments }
            let text = segments.map { Self.stripSpecialTokens($0.text) }.joined(separator: " ")
            let detail = segments.map { String(format: "[%.1f-%.1f lp=%.2f ns=%.2f cr=%.2f t=%.1f]", $0.start, $0.end, $0.avgLogprob, $0.noSpeechProb, $0.compressionRatio, $0.temperature) }.joined()
            lines.append("\(name): segments=\(segments.count) \(detail) text=\(text)")
        }
        return lines
    }

    /// WhisperKit returns nothing for audio of one second or less (its last window must be longer than
    /// 1 s), so a one-word dictation such as "Ahoj" or "Dobře" came back empty. Short audio gets
    /// silence appended up to 1.5 s. Measured with the evaluation harness.
    static func padded(_ samples: [Float]) -> [Float] {
        let minimum = 24_000
        guard samples.count < minimum else { return samples }
        return samples + [Float](repeating: 0, count: minimum - samples.count)
    }

    /// Removes Whisper control tokens such as "<|0.00|>" or "<|cs|>" from segment text.
    static func stripSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
