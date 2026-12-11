import CoreML
import CryptoKit
import Darwin
import Foundation
import FluidAudio

public struct SharedModelFileEntry: Codable, Equatable, Sendable {
    public let relativePath: String
    public let bytes: Int64
    public let sha256: String

    public init(relativePath: String, bytes: Int64, sha256: String) {
        self.relativePath = relativePath
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public struct SharedModelManifest: Codable, Equatable, Sendable {
    public let schema: Int
    public let versionKey: String
    public let fluidAudioRevision: String
    public let createdAt: String
    public let totalBytes: Int64
    public let bundleDigest: String
    public let files: [SharedModelFileEntry]
}

/// Shared, SHA-256-verified, multi-app model cache for NVIDIA Parakeet CoreML artifacts.
///
/// Stores each model version once inside the shared Estate App Group (`group.com.jflam.estate.shared`)
/// so Knowledge Estate, Heeler, and Speech Estate share a single ~595 MB on-disk copy instead of
/// duplicating weights in every app container. Uses an advisory `flock`, atomic staging directory swap,
/// and streaming CryptoKit SHA-256 manifest verification to guarantee bit-for-bit integrity.
public enum SharedParakeetModelStore {
    public static let appGroupID = "group.com.jflam.estate.shared"
    public static let pinnedFluidAudioRevision = "db4a69cf3021ef8bea45c105dcf782d135595685"
    public static let manifestFileName = ".estate-manifest.json"

    private static let verifiedLock = NSLock()
    private nonisolated(unsafe) static var verifiedDigestsByPath: [String: String] = [:]

    /// True when the current process has access to the shared Estate App Group container.
    public static var isUsingSharedAppGroup: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    /// Root folder holding shared Parakeet model directories (or local fallback if App Group is absent).
    public static func rootDirectory() -> URL {
        if let groupRoot = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return groupRoot
                .appendingPathComponent("EstateModels", isDirectory: true)
                .appendingPathComponent("ParakeetASR", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("EstateModels", isDirectory: true)
            .appendingPathComponent("ParakeetASR", isDirectory: true)
    }

    public static func versionKey(for version: AsrModelVersion) -> String {
        switch version {
        case .ultra: return "ultra"
        case .bark3Clean: return "bark3-clean"
        case .phonon2: return "phonon-2"
        case .v3: return "tdt-v3"
        case .v2: return "tdt-v2"
        @unknown default: return "model-\(String(describing: version))"
        }
    }

    /// Exact leaf directory name FluidAudio's `AsrModels` expects (`version.repo.folderName`).
    public static func repoFolderName(for version: AsrModelVersion) -> String {
        AsrModels.defaultCacheDirectory(for: version).lastPathComponent
    }

    public static func modelDirectory(for version: AsrModelVersion, root: URL? = nil) -> URL {
        let base = root ?? rootDirectory()
        return base.appendingPathComponent(repoFolderName(for: version), isDirectory: true)
    }

    /// Fast readiness check: true if the shared directory has a valid model + manifest,
    /// OR if the legacy per-app cache holds a complete model ready for zero-download migration.
    public static func isModelReady(_ version: AsrModelVersion, root: URL? = nil) -> Bool {
        let sharedDir = modelDirectory(for: version, root: root)
        let manifestURL = sharedDir.appendingPathComponent(manifestFileName)
        if FileManager.default.fileExists(atPath: manifestURL.path),
           AsrModels.modelsExist(at: sharedDir, version: version) {
            return true
        }
        // Check legacy per-app cache so existing downloads migrate without re-downloading.
        let legacyDir = AsrModels.defaultCacheDirectory(for: version)
        return AsrModels.modelsExist(at: legacyDir, version: version)
    }

    /// Returns the short 12-char SHA-256 bundle digest if a verified manifest exists for `version`.
    public static func shortDigest(for version: AsrModelVersion, root: URL? = nil) -> String? {
        let dir = modelDirectory(for: version, root: root)
        guard let manifest = readManifest(in: dir) else { return nil }
        return String(manifest.bundleDigest.prefix(12))
    }

    /// Ensures the shared model is present and SHA-256 verified (migrating a legacy per-app copy
    /// or downloading atomically under an exclusive flock if needed), then loads it for CoreML ANE.
    public static func downloadAndLoad(
        version: AsrModelVersion,
        configuration: MLModelConfiguration,
        encoderComputeUnits: MLComputeUnits = .cpuAndNeuralEngine,
        root: URL? = nil,
        progressHandler: ProgressHandler? = nil
    ) async throws -> AsrModels {
        let baseRoot = root ?? rootDirectory()
        let key = versionKey(for: version)
        let finalDir = modelDirectory(for: version, root: baseRoot)

        // Fast path: already verified once in this process and files still exist.
        if let cached = cachedVerifiedDigest(for: finalDir.path),
           !cached.isEmpty,
           AsrModels.modelsExist(at: finalDir, version: version),
           readManifest(in: finalDir)?.bundleDigest == cached {
            return try await AsrModels.load(
                from: finalDir,
                configuration: configuration,
                version: version,
                encoderComputeUnits: encoderComputeUnits,
                progressHandler: progressHandler
            )
        }

        // Verify existing shared copy under lock; migrate or download atomically if missing/corrupt.
        let readyDir = try await prepareVerifiedDirectory(
            version: version,
            versionKey: key,
            baseRoot: baseRoot,
            finalDir: finalDir,
            encoderComputeUnits: encoderComputeUnits,
            progressHandler: progressHandler
        )

        return try await AsrModels.load(
            from: readyDir,
            configuration: configuration,
            version: version,
            encoderComputeUnits: encoderComputeUnits,
            progressHandler: progressHandler
        )
    }

    private static func prepareVerifiedDirectory(
        version: AsrModelVersion,
        versionKey: String,
        baseRoot: URL,
        finalDir: URL,
        encoderComputeUnits: MLComputeUnits,
        progressHandler: ProgressHandler?
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
        let lockURL = baseRoot.appendingPathComponent(".\(versionKey).lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        if fd >= 0 {
            flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }

        // 1. Re-check under exclusive lock: maybe another Estate app just finished downloading it.
        if AsrModels.modelsExist(at: finalDir, version: version),
           let verified = verifyDirectory(finalDir, expectedVersionKey: versionKey) {
            rememberVerifiedDigest(verified.bundleDigest, for: finalDir.path)
            return finalDir
        }

        // 2. Zero-download migration from this app's legacy per-app FluidAudio cache if present.
        let folderName = repoFolderName(for: version)
        let legacyDir = AsrModels.defaultCacheDirectory(for: version)
        if legacyDir.standardizedFileURL != finalDir.standardizedFileURL,
           AsrModels.modelsExist(at: legacyDir, version: version) {
            let stagingParent = baseRoot.appendingPathComponent(".\(versionKey).migrate-\(UUID().uuidString)", isDirectory: true)
            let stagingModelDir = stagingParent.appendingPathComponent(folderName, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: stagingParent) }
            try FileManager.default.createDirectory(at: stagingParent, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: legacyDir, to: stagingModelDir)
            let manifest = try writeManifest(in: stagingModelDir, versionKey: versionKey)
            try atomicReplace(target: finalDir, with: stagingModelDir)
            // Reclaim duplicate space in legacy per-app container now that shared copy is sealed.
            try? FileManager.default.removeItem(at: legacyDir)
            rememberVerifiedDigest(manifest.bundleDigest, for: finalDir.path)
            return finalDir
        }

        // 3. Clean atomic download into a staging parent whose child has FluidAudio's exact repo folder name,
        //    then hash + seal + atomically move into `finalDir`.
        let stagingParent = baseRoot.appendingPathComponent(".\(versionKey).tmp-\(UUID().uuidString)", isDirectory: true)
        let stagingModelDir = stagingParent.appendingPathComponent(folderName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingParent) }
        try FileManager.default.createDirectory(at: stagingParent, withIntermediateDirectories: true)

        _ = try await AsrModels.download(
            to: stagingModelDir,
            force: true,
            version: version,
            encoderComputeUnits: encoderComputeUnits,
            progressHandler: progressHandler
        )
        let manifest = try writeManifest(in: stagingModelDir, versionKey: versionKey)
        try atomicReplace(target: finalDir, with: stagingModelDir)
        rememberVerifiedDigest(manifest.bundleDigest, for: finalDir.path)
        return finalDir
    }

    private static func atomicReplace(target: URL, with staging: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
        try fm.moveItem(at: staging, to: target)
    }

    /// Computes a deterministic SHA-256 manifest over every regular file inside `directory`
    /// and writes `.estate-manifest.json` atomically.
    @discardableResult
    public static func writeManifest(
        in directory: URL,
        versionKey: String,
        revision: String = pinnedFluidAudioRevision
    ) throws -> SharedModelManifest {
        let entries = try hashDirectoryFiles(directory)
        let bundleDigest = computeBundleDigest(entries)
        let totalBytes = entries.reduce(Int64(0)) { $0 + $1.bytes }
        let manifest = SharedModelManifest(
            schema: 1,
            versionKey: versionKey,
            fluidAudioRevision: revision,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            totalBytes: totalBytes,
            bundleDigest: bundleDigest,
            files: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        let manifestURL = directory.appendingPathComponent(manifestFileName)
        try data.write(to: manifestURL, options: .atomic)
        return manifest
    }

    /// Reads `.estate-manifest.json` without rehashing files.
    public static func readManifest(in directory: URL) -> SharedModelManifest? {
        let manifestURL = directory.appendingPathComponent(manifestFileName)
        guard let data = try? Data(contentsOf: manifestURL) else { return nil }
        return try? JSONDecoder().decode(SharedModelManifest.self, from: data)
    }

    /// Verifies that every file in `.estate-manifest.json` exists with exact byte length and SHA-256 digest,
    /// and that `bundleDigest`, `versionKey`, and `fluidAudioRevision` all match.
    public static func verifyDirectory(
        _ directory: URL,
        expectedVersionKey: String,
        expectedRevision: String = pinnedFluidAudioRevision
    ) -> SharedModelManifest? {
        guard let manifest = readManifest(in: directory),
              manifest.schema == 1,
              manifest.versionKey == expectedVersionKey,
              manifest.fluidAudioRevision == expectedRevision,
              !manifest.files.isEmpty,
              computeBundleDigest(manifest.files) == manifest.bundleDigest else {
            return nil
        }

        let fm = FileManager.default
        for entry in manifest.files {
            // Reject any path traversal in manifest entries.
            guard !entry.relativePath.isEmpty,
                  !entry.relativePath.hasPrefix("/"),
                  !entry.relativePath.contains("..") else {
                return nil
            }
            let fileURL = directory.appendingPathComponent(entry.relativePath)
            guard fm.fileExists(atPath: fileURL.path),
                  let actual = try? hashFile(fileURL),
                  actual.bytes == entry.bytes,
                  actual.sha256 == entry.sha256 else {
                return nil
            }
        }
        return manifest
    }

    public static func totalCachedBytes(versions: [AsrModelVersion], root: URL? = nil) -> Int64 {
        let fm = FileManager.default
        var seen = Set<String>()
        var total: Int64 = 0
        for version in versions {
            let dir = modelDirectory(for: version, root: root).standardizedFileURL
            guard seen.insert(dir.path).inserted, fm.fileExists(atPath: dir.path) else { continue }
            total += directorySize(at: dir)
        }
        return total
    }

    public static func deleteAllCachedModels(versions: [AsrModelVersion], root: URL? = nil) throws {
        let fm = FileManager.default
        clearVerifiedCache()
        for version in versions {
            let sharedDir = modelDirectory(for: version, root: root)
            if fm.fileExists(atPath: sharedDir.path) {
                try fm.removeItem(at: sharedDir)
            }
            let legacyDir = AsrModels.defaultCacheDirectory(for: version)
            if fm.fileExists(atPath: legacyDir.path) {
                try fm.removeItem(at: legacyDir)
            }
        }
    }

    // MARK: - Hashing Helpers

    private static func hashDirectoryFiles(_ directory: URL) throws -> [SharedModelFileEntry] {
        let fm = FileManager.default
        let resolvedRoot = directory.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return []
        }

        var entries: [SharedModelFileEntry] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let resolvedFile = fileURL.standardizedFileURL.resolvingSymlinksInPath()
            guard resolvedFile.path.hasPrefix(rootPrefix) else { continue }
            let rel = String(resolvedFile.path.dropFirst(rootPrefix.count))
            if rel == manifestFileName || rel.hasSuffix("/" + manifestFileName) { continue }
            let hashed = try hashFile(resolvedFile)
            entries.append(SharedModelFileEntry(relativePath: rel, bytes: hashed.bytes, sha256: hashed.sha256))
        }
        entries.sort { $0.relativePath < $1.relativePath }
        return entries
    }

    private static func hashFile(_ url: URL) throws -> (bytes: Int64, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        let chunkSize = 1_048_576 // 1 MiB streaming chunks
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            total += Int64(chunk.count)
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (total, hex)
    }

    private static func computeBundleDigest(_ entries: [SharedModelFileEntry]) -> String {
        let canonical = entries
            .sorted { $0.relativePath < $1.relativePath }
            .map { "\($0.relativePath):\($0.bytes):\($0.sha256)" }
            .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var sum: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  let sz = vals.fileSize else { continue }
            sum += Int64(sz)
        }
        return sum
    }

    private static func cachedVerifiedDigest(for path: String) -> String? {
        verifiedLock.lock()
        defer { verifiedLock.unlock() }
        return verifiedDigestsByPath[path]
    }

    private static func rememberVerifiedDigest(_ digest: String, for path: String) {
        verifiedLock.lock()
        defer { verifiedLock.unlock() }
        verifiedDigestsByPath[path] = digest
    }

    private static func clearVerifiedCache() {
        verifiedLock.lock()
        defer { verifiedLock.unlock() }
        verifiedDigestsByPath.removeAll()
    }
}
