import Foundation
import FluidAudio

/// Result of running Layer 2 (FluidAudio CTC acoustic vocabulary boosting) + Layer 1 (deterministic rules).
public struct ParakeetPostProcessResult: Sendable, Equatable {
    /// Raw text produced by Parakeet before vocabulary corrections.
    public let rawText: String
    /// Final text after Layer 2 CTC boosting (when active) + Layer 1 deterministic replacement rules.
    public let text: String
    /// True when Layer 2 CTC acoustic boosting modified the transcript.
    public let ctcApplied: Bool
    /// True when Layer 1 deterministic rules modified the transcript.
    public let layer1Applied: Bool

    public init(rawText: String, text: String, ctcApplied: Bool, layer1Applied: Bool) {
        self.rawText = rawText
        self.text = text
        self.ctcApplied = ctcApplied
        self.layer1Applied = layer1Applied
    }
}

/// Shared Layer 2 FluidAudio CTC Vocabulary Boosting engine (`parakeet-ctc-110m`).
///
/// - Stores the companion CTC 110M CoreML model ONCE in the shared App Group (`group.com.jflam.estate.shared`)
///   alongside Parakeet Ultra so Knowledge Estate, Heeler, and Speech Estate share a single download.
/// - Uses FluidAudio's dictation-calibrated thresholds (`cbw: 0, minSimilarity: 0.7`) and
///   `hasCTCRescoringCandidates` preflight so ordinary speech pays zero CTC inference cost.
/// - Automatically disables itself inside memory-constrained iOS app extensions (`.appex`).
public actor SharedVocabularyBooster {
    public static let shared = SharedVocabularyBooster()

    private var ctcModels: CtcModels?
    private var session: VocabularyBoostingSession?
    private var sessionVocabStamp: String = ""
    private var isWarming = false

    public nonisolated static func sharedCtcDirectory(root: URL? = nil) -> URL {
        let base = root ?? SharedParakeetModelStore.rootDirectory()
        return base.appendingPathComponent(CtcModelVariant.ctc110m.repo.folderName, isDirectory: true)
    }

    public nonisolated static var isCtcModelCached: Bool {
        CtcModels.modelsExist(at: sharedCtcDirectory())
    }

    /// Preload (and lazily download if absent) the shared CTC 110M vocabulary booster in the background.
    /// Safe to call from any host app; automatically skipped inside `.appex` keyboard extensions.
    public func warmUpIfEnabled() async {
        guard !SpeechVocabularyStore.isAppExtension, SpeechVocabularyStore.isCTCBoostEnabled else { return }
        if ctcModels != nil || isWarming { return }
        isWarming = true
        defer { isWarming = false }

        do {
            let dir = Self.sharedCtcDirectory()
            try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
            let models = try await CtcModels.downloadAndLoad(to: dir, variant: .ctc110m)
            self.ctcModels = models
            let snapshot = SpeechVocabularyStore.loadCached()
            try await rebuildSessionIfNeeded(snapshot: snapshot, models: models)
        } catch {
            // Never fail dictation if CTC download/load fails (e.g. offline first run).
        }
    }

    /// Run Layer 2 CTC acoustic vocabulary rescoring when enabled, cached/loaded, and preflight finds candidates.
    public func rescoreIfNeeded(
        text: String,
        tokenTimings: [TokenTiming]?,
        audioSamples: [Float],
        snapshot: SpeechVocabularySnapshot
    ) async -> (text: String, applied: Bool) {
        guard !SpeechVocabularyStore.isAppExtension,
              SpeechVocabularyStore.isCTCBoostEnabled,
              !text.isEmpty,
              let timings = tokenTimings, !timings.isEmpty,
              !audioSamples.isEmpty else {
            return (text, false)
        }

        // If CTC isn't loaded yet: load synchronously ONLY if already on disk; otherwise trigger background download
        // so the current dictation never stalls waiting on a 110 MB network download.
        if ctcModels == nil {
            if Self.isCtcModelCached {
                await warmUpIfEnabled()
            } else {
                Task.detached(priority: .utility) {
                    await SharedVocabularyBooster.shared.warmUpIfEnabled()
                }
                return (text, false)
            }
        }

        guard let models = ctcModels else { return (text, false) }
        do {
            try await rebuildSessionIfNeeded(snapshot: snapshot, models: models)
        } catch {
            return (text, false)
        }
        guard let activeSession = session else { return (text, false) }

        // Zero-cost preflight: skip CTC inference completely when no vocabulary term is plausibly present.
        guard activeSession.hasCTCRescoringCandidates(text: text, tokenTimings: timings) else {
            return (text, false)
        }

        if let out = await activeSession.rescore(text: text, tokenTimings: timings, audioSamples: audioSamples),
           out.wasModified,
           !out.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (out.text, true)
        }
        return (text, false)
    }

    private func rebuildSessionIfNeeded(snapshot: SpeechVocabularySnapshot, models: CtcModels) async throws {
        let stamp = "\(snapshot.updatedAt)#\(snapshot.terms.count)#\(snapshot.estateTerms.count)"
        if session != nil && sessionVocabStamp == stamp { return }

        var seen = Set<String>()
        var customTerms: [CustomVocabularyTerm] = []

        for t in snapshot.terms {
            let clean = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 3 else { continue }
            let key = clean.lowercased()
            guard seen.insert(key).inserted else { continue }
            customTerms.append(CustomVocabularyTerm(text: clean, weight: t.weight, aliases: t.aliases))
            if customTerms.count >= 120 { break }
        }
        if customTerms.count < 120 {
            for estateTerm in snapshot.estateTerms {
                let clean = estateTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                guard clean.count >= 3 else { continue }
                let key = clean.lowercased()
                guard seen.insert(key).inserted else { continue }
                customTerms.append(CustomVocabularyTerm(text: clean, weight: 1.15))
                if customTerms.count >= 120 { break }
            }
        }

        guard !customTerms.isEmpty else {
            session = nil
            sessionVocabStamp = stamp
            return
        }

        let context = CustomVocabularyContext(terms: customTerms)
        // Dictation-calibrated thresholds recommended by FluidAudio (#967): avoids false replacements on normal English.
        let thresholds = VocabularyBoostingSession.Thresholds(cbw: 0, minSimilarity: 0.7)
        self.session = try await VocabularyBoostingSession(
            vocabulary: context,
            ctcModels: models,
            config: .default,
            thresholds: thresholds
        )
        self.sessionVocabStamp = stamp
    }
}

/// Unified post-processing pipeline shared by Knowledge Estate, Heeler, and Speech Estate.
public enum ParakeetPostProcessor {
    /// Applies Layer 2 (FluidAudio CTC acoustic boosting in host apps) followed by Layer 1 (deterministic rules).
    public static func process(
        asrResult: ASRResult,
        audioSamples: [Float],
        applyCTCBoost: Bool = true
    ) async -> ParakeetPostProcessResult {
        let raw = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return ParakeetPostProcessResult(rawText: "", text: "", ctcApplied: false, layer1Applied: false)
        }
        let snapshot = SpeechVocabularyStore.loadCached()

        var working = raw
        var ctcApplied = false
        if applyCTCBoost {
            let ctc = await SharedVocabularyBooster.shared.rescoreIfNeeded(
                text: working,
                tokenTimings: asrResult.tokenTimings,
                audioSamples: audioSamples,
                snapshot: snapshot
            )
            working = ctc.text
            ctcApplied = ctc.applied
        }

        let afterLayer1 = SpeechVocabularyStore.applyLayer1(working, snapshot: snapshot)
        return ParakeetPostProcessResult(
            rawText: raw,
            text: afterLayer1,
            ctcApplied: ctcApplied,
            layer1Applied: afterLayer1 != working
        )
    }
}
