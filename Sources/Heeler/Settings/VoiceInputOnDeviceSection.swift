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
        .onAppear {
            selectedModel = .current
            isInstalled = EstateParakeetEngine.isModelCached(selectedModel)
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
                downloadError = String(localized: "The Parakeet model could not be downloaded.")
            }
        }
    }
}
