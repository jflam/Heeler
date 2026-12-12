import SwiftUI
import HeelerDomain
import ParakeetASR

/// On Device's NVIDIA Parakeet speech model (local Apple Neural Engine).
@available(iOS 26.0, *)
struct VoiceInputOnDeviceSection: View {
    @Binding var language: String
    @State private var selectedModel: EstateParakeetModel = .current
    @State private var isInstalled: Bool = EstateParakeetEngine.isModelCached(.current)
    @State private var downloadProgress: Double?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloadError: String?
    @State private var ctcBoostEnabled: Bool = SpeechVocabularyStore.isCTCBoostEnabled
    @State private var autoPolishEnabled: Bool = SpeechVocabularyStore.isAutoPolishEnabled
    @State private var ruleCount: Int = SpeechVocabularyStore.loadCached().replacements.count
    @State private var termCount: Int = SpeechVocabularyStore.loadCached().terms.count
    @State private var isSyncingVocab: Bool = false

    var body: some View {
        Section {
            Picker("Parakeet Model", selection: $selectedModel) {
                ForEach(EstateParakeetModel.allCases) { model in
                    Text(model.shortName).tag(model)
                }
            }
            .onChange(of: selectedModel) { _, next in
                EstateParakeetModel.save(next)
                downloadTask?.cancel()
                downloadTask = nil
                downloadProgress = nil
                downloadError = nil
                isInstalled = EstateParakeetEngine.isModelCached(next)
                if isInstalled {
                    EstateParakeetVoice.prewarmIfCached()
                }
            }
            Text(selectedModel.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            modelRow
            if let downloadError {
                Text(downloadError).foregroundStyle(.errorInk)
            }
        } footer: {
            Text("Runs NVIDIA Parakeet locally on the Apple Neural Engine. Audio never leaves this device.")
        }
        Section {
            Toggle("Acoustic vocabulary boost (CTC)", isOn: $ctcBoostEnabled)
                .onChange(of: ctcBoostEnabled) { _, next in
                    SpeechVocabularyStore.isCTCBoostEnabled = next
                    if next {
                        Task { await SharedVocabularyBooster.shared.warmUpIfEnabled() }
                    }
                }
            Toggle("Auto-polish dictation (Haiku)", isOn: $autoPolishEnabled)
                .onChange(of: autoPolishEnabled) { _, next in
                    SpeechVocabularyStore.isAutoPolishEnabled = next
                }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(ruleCount) rules · \(termCount) boosted terms")
                        .font(.subheadline)
                    Text("Shared with Knowledge Estate & Speech Estate")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(isSyncingVocab ? "Syncing…" : "Sync") {
                    isSyncingVocab = true
                    Task {
                        let snap = await SpeechVocabularyStore.syncFromEstate(force: true)
                        ruleCount = snap.replacements.count
                        termCount = snap.terms.count + snap.estateTerms.count
                        isSyncingVocab = false
                        await SharedVocabularyBooster.shared.warmUpIfEnabled()
                    }
                }
                .disabled(isSyncingVocab)
            }
        } header: {
            Text("Estate Speech Correction")
        } footer: {
            Text("Leave Auto-polish off to use the on-demand ✨ button beside the mic when a transcript needs cleanup.")
        }
        .onAppear {
            selectedModel = .current
            isInstalled = EstateParakeetEngine.isModelCached(selectedModel)
            ctcBoostEnabled = SpeechVocabularyStore.isCTCBoostEnabled
            autoPolishEnabled = SpeechVocabularyStore.isAutoPolishEnabled
            let snap = SpeechVocabularyStore.loadCached()
            ruleCount = snap.replacements.count
            termCount = snap.terms.count + snap.estateTerms.count
        }
        .onDisappear {
            downloadTask?.cancel()
            downloadTask = nil
            downloadProgress = nil
        }
    }

    @ViewBuilder
    private var modelRow: some View {
        if isInstalled {
            let tag: String = {
                let scope = SharedParakeetModelStore.isUsingSharedAppGroup ? "Shared" : "Installed"
                if let sha = SharedParakeetModelStore.shortDigest(for: selectedModel.fluidVersion) {
                    return "\(scope) · sha256:\(sha)"
                }
                return scope
            }()
            LabeledContent("Speech Model", value: tag)
        } else if let progress = downloadProgress {
            ProgressView(value: progress) { Text("Downloading \(selectedModel.shortName)…") }
        } else {
            Button("Download \(selectedModel.shortName)", action: startDownload)
        }
    }

    private func startDownload() {
        let target = selectedModel
        guard downloadTask == nil else { return }
        downloadProgress = 0.02
        downloadError = nil
        downloadTask = Task {
            do {
                try await EstateParakeetEngine.shared.ensureLoaded(target) { frac in
                    Task { @MainActor in
                        if selectedModel == target {
                            downloadProgress = frac
                        }
                    }
                }
                guard !Task.isCancelled, selectedModel == target else { return }
                downloadProgress = nil
                downloadTask = nil
                isInstalled = EstateParakeetEngine.isModelCached(target)
            } catch {
                guard !Task.isCancelled else { return }
                downloadProgress = nil
                downloadTask = nil
                isInstalled = EstateParakeetEngine.isModelCached(target)
                downloadError = "Download failed: \(error.localizedDescription)" 
            }
        }
    }
}
