@preconcurrency import AVFoundation
import CoreML
import Foundation
import HeelerDomain
import ParakeetASR

/// Local NVIDIA Parakeet model options for Heeler's on-device microphone button.
enum EstateParakeetModel: String, CaseIterable, Identifiable, Sendable {
    case ultra = "ultra"
    case bark3Clean = "bark3Clean"
    case phonon2 = "phonon2"
    case v3 = "v3"

    static let defaultsKey = "estate.parakeet.model"

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .ultra: return "Parakeet Ultra"
        case .bark3Clean: return "Bark 3.0 Clean"
        case .phonon2: return "Phonon-2"
        case .v3: return "Parakeet TDT v3"
        }
    }

    var subtitle: String {
        switch self {
        case .ultra: return "Best overall · 25 languages (~595 MB)"
        case .bark3Clean: return "English · strips filler words (~410 MB)"
        case .phonon2: return "Compact English · fastest (~321 MB)"
        case .v3: return "Multilingual TDT v3 (~600 MB)"
        }
    }

    var fluidVersion: AsrModelVersion {
        switch self {
        case .ultra: return .ultra
        case .bark3Clean: return .bark3Clean
        case .phonon2: return .phonon2
        case .v3: return .v3
        }
    }

    static var current: EstateParakeetModel {
        let raw = UserDefaults.standard.string(forKey: defaultsKey)
        return raw.flatMap(EstateParakeetModel.init(rawValue:)) ?? .ultra
    }

    static func save(_ choice: EstateParakeetModel) {
        UserDefaults.standard.set(choice.rawValue, forKey: defaultsKey)
    }
}

/// Shared actor owning the CoreML Apple Neural Engine Parakeet TDT model inside Heeler.
actor EstateParakeetEngine {
    static let shared = EstateParakeetEngine()

    private var manager: AsrManager?
    private var loaded: EstateParakeetModel?
    private var decoderLayers: Int = 2

    nonisolated static func isModelCached(_ choice: EstateParakeetModel) -> Bool {
        SharedParakeetModelStore.isModelReady(choice.fluidVersion)
    }

    func ensureLoaded(
        _ choice: EstateParakeetModel,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        if loaded == choice, manager != nil {
            onProgress?(1.0)
            return
        }
        if let existing = manager {
            await existing.cleanup()
            manager = nil
            loaded = nil
        }

        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = .cpuAndNeuralEngine
        let version = choice.fluidVersion
        let models = try await SharedParakeetModelStore.downloadAndLoad(
            version: version,
            configuration: mlConfig,
            encoderComputeUnits: .cpuAndNeuralEngine,
            progressHandler: { progress in
                onProgress?(progress.fractionCompleted)
            }
        )
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        manager = asr
        loaded = choice
        decoderLayers = version.decoderLayers
        onProgress?(1.0)
    }

    func transcribe(samples: [Float]) async throws -> ParakeetPostProcessResult {
        guard let manager else {
            throw DeviceVoiceTranscriberError.modelNotInstalled
        }
        guard samples.count >= 3_200 else {
            return ParakeetPostProcessResult(rawText: "", text: "", ctcApplied: false, layer1Applied: false)
        }
        var state = try TdtDecoderState(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(samples, decoderState: &state)
        var processed = await ParakeetPostProcessor.process(asrResult: result, audioSamples: samples, applyCTCBoost: true)
        if !processed.text.isEmpty && SpeechVocabularyStore.isAutoPolishEnabled {
            if let polished = try? await SpeechVocabularyStore.polish(text: processed.text, rawText: processed.rawText),
               polished.changed, !polished.polished.isEmpty {
                processed = ParakeetPostProcessResult(
                    rawText: processed.rawText,
                    text: polished.polished,
                    ctcApplied: processed.ctcApplied,
                    layer1Applied: true
                )
            }
        }
        return processed
    }
}

private final class ParakeetPCMCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    func append(buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var chunk = [Float](repeating: 0, count: count)
        if let i16 = buffer.int16ChannelData?[0] {
            for i in 0..<count {
                chunk[i] = Float(i16[i]) / 32_768.0
            }
        } else if let f32 = buffer.floatChannelData?[0] {
            for i in 0..<count {
                chunk[i] = f32[i]
            }
        } else {
            return
        }
        lock.lock()
        samples.append(contentsOf: chunk)
        lock.unlock()
    }

    func takeAll() -> [Float] {
        lock.lock()
        let out = samples
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        return out
    }

    func clear() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

/// Drop-in `VoiceStreamRecognizer` binding Heeler's microphone button directly to local NVIDIA Parakeet on the ANE.
@MainActor
final class EstateParakeetTranscriber: VoiceStreamRecognizer {
    private let model: EstateParakeetModel
    private let collector = ParakeetPCMCollector()
    private var active = false

    init(model: EstateParakeetModel = .current) {
        self.model = model
    }

    func start(onText: @escaping @MainActor (VoiceHeard) -> Void) async throws -> VoiceAudioSink {
        guard EstateParakeetEngine.isModelCached(model) else {
            throw DeviceVoiceTranscriberError.modelNotInstalled
        }
        try await EstateParakeetEngine.shared.ensureLoaded(model)
        if Task.isCancelled { throw CancellationError() }
        collector.clear()
        active = true
        onText(VoiceHeard())
        let sinkCollector = collector
        return { buffer in
            sinkCollector.append(buffer: buffer)
        }
    }

    func finish() async throws -> String {
        guard active else { return "" }
        active = false
        let samples = collector.takeAll()
        let processed = try await EstateParakeetEngine.shared.transcribe(samples: samples)
        if !processed.text.isEmpty {
            EstateDictationTracker.shared.recordDictation(text: processed.text, rawText: processed.rawText)
        }
        return processed.text
    }

    func cancel() {
        active = false
        collector.clear()
    }
}

enum EstateParakeetVoice {
    @MainActor
    static func recognizers() -> VoiceRecognizers {
        var r = VoiceRecognizers.system()
        r.onDevice = { _, _ in
            EstateParakeetTranscriber(model: .current)
        }
        r.installOnDeviceModel = { _, progress in
            let choice = EstateParakeetModel.current
            do {
                try await EstateParakeetEngine.shared.ensureLoaded(choice) { frac in
                    Task { @MainActor in
                        progress(frac)
                    }
                }
            } catch {
                throw DeviceVoiceTranscriberError.downloadFailed
            }
        }
        return r
    }

    /// Quietly warms the selected Parakeet model, shared vocabulary, and Layer 2 CTC booster at launch.
    static func prewarmIfCached() {
        Task(priority: .utility) {
            _ = await SpeechVocabularyStore.syncFromEstate()
            await SharedVocabularyBooster.shared.warmUpIfEnabled()
        }
        let choice = EstateParakeetModel.current
        guard EstateParakeetEngine.isModelCached(choice) else { return }
        Task(priority: .utility) {
            try? await EstateParakeetEngine.shared.ensureLoaded(choice)
        }
    }
}

/// Shared UI tracker for Heeler composer ✨ Polish gesture, Undo, and Fluid-Voice-style edit learning.
@MainActor
@Observable
final class EstateDictationTracker {
    static let shared = EstateDictationTracker()

    var lastDictatedText: String? = nil
    var lastRawText: String? = nil
    var polishUndoText: String? = nil
    var isPolishing: Bool = false
    var pendingSuggestions: [SpeechCorrectionSuggestion] = []
    var statusNotice: String? = nil

    func recordDictation(text: String, rawText: String) {
        if let existing = lastDictatedText, !existing.isEmpty {
            lastDictatedText = "\(existing) \(text)"
        } else {
            lastDictatedText = text
        }
        if let existingRaw = lastRawText, !existingRaw.isEmpty {
            lastRawText = "\(existingRaw) \(rawText)"
        } else {
            lastRawText = rawText
        }
        polishUndoText = nil
        statusNotice = nil
    }

    func handleDraftSent(_ submitted: String) {
        let clean = submitted.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dictated = lastDictatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !dictated.isEmpty,
           !clean.isEmpty,
           dictated != clean {
            let existing = SpeechVocabularyStore.loadCached().replacements
            let learned = TranscriptEditLearner.suggestCorrections(raw: dictated, edited: clean, existingRules: existing)
            if !learned.isEmpty {
                mergeSuggestions(learned)
            }
        }
        lastDictatedText = nil
        lastRawText = nil
        polishUndoText = nil
    }

    func clearDraftTracking() {
        lastDictatedText = nil
        lastRawText = nil
        polishUndoText = nil
    }

    func mergeSuggestions(_ items: [SpeechCorrectionSuggestion]) {
        var seen = Set(pendingSuggestions.map { $0.from.lowercased() })
        for item in items where seen.insert(item.from.lowercased()).inserted {
            pendingSuggestions.append(item)
        }
        if pendingSuggestions.count > 4 {
            pendingSuggestions = Array(pendingSuggestions.prefix(4))
        }
    }

    func remember(_ suggestion: SpeechCorrectionSuggestion) {
        pendingSuggestions.removeAll { $0.id == suggestion.id }
        Task {
            _ = await SpeechVocabularyStore.learnCorrections([suggestion])
            self.statusNotice = "Remembered \(suggestion.from) → \(suggestion.to)"
            try? await Task.sleep(for: .seconds(3))
            if self.statusNotice == "Remembered \(suggestion.from) → \(suggestion.to)" {
                self.statusNotice = nil
            }
        }
    }

    func dismissSuggestions() {
        pendingSuggestions = []
    }
}
