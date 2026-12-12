import Foundation

public struct SpeechReplacementRule: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let from: String
    public let to: String
    public let source: String
    public let createdAt: String

    public init(id: String, from: String, to: String, source: String = "manual", createdAt: String = "") {
        self.id = id
        self.from = from
        self.to = to
        self.source = source
        self.createdAt = createdAt
    }
}

public struct SpeechVocabTerm: Codable, Equatable, Sendable {
    public let text: String
    public let aliases: [String]?
    public let weight: Float?
    public let source: String?

    public init(text: String, aliases: [String]? = nil, weight: Float? = nil, source: String? = "manual") {
        self.text = text
        self.aliases = aliases
        self.weight = weight
        self.source = source
    }
}

public struct SpeechVocabularySnapshot: Codable, Equatable, Sendable {
    public let schema: Int
    public let updatedAt: String
    public let replacements: [SpeechReplacementRule]
    public let terms: [SpeechVocabTerm]
    public let estateTerms: [String]

    public init(
        schema: Int = 1,
        updatedAt: String = "",
        replacements: [SpeechReplacementRule] = [],
        terms: [SpeechVocabTerm] = [],
        estateTerms: [String] = []
    ) {
        self.schema = schema
        self.updatedAt = updatedAt
        self.replacements = replacements
        self.terms = terms
        self.estateTerms = estateTerms
    }
}

public struct SpeechCorrectionSuggestion: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(from.lowercased())=>\(to)" }
    public let from: String
    public let to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public struct SpeechPolishResult: Codable, Equatable, Sendable {
    public let polished: String
    public let changed: Bool
    public let suggestions: [SpeechCorrectionSuggestion]
    public let elapsedMs: Int

    public init(polished: String, changed: Bool, suggestions: [SpeechCorrectionSuggestion] = [], elapsedMs: Int = 0) {
        self.polished = polished
        self.changed = changed
        self.suggestions = suggestions
        self.elapsedMs = elapsedMs
    }
}

/// Shared Estate speech vocabulary cache, Layer 1 deterministic replacement engine,
/// and Knowledge Estate backend sync client (`https://knowledge.home.iunknown.com/api/speech/*`).
///
/// Stored once inside the shared App Group (`group.com.jflam.estate.shared`) so Knowledge Estate,
/// Heeler, and Speech Estate (including the keyboard extension) immediately share every learned correction.
public enum SpeechVocabularyStore {
    public static let defaultBaseURL = URL(string: "https://knowledge.home.iunknown.com")!
    public static let fileName = "vocabulary.json"

    private static let ctcEnabledKey = "estate.speech.ctcBoostEnabled"
    private static let autoPolishKey = "estate.speech.autoPolishEnabled"
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var memoryCache: SpeechVocabularySnapshot?
    private nonisolated(unsafe) static var lastSyncAttempt: Date?

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: SharedParakeetModelStore.appGroupID) ?? .standard
    }

    /// True when running inside an iOS App Extension (e.g. SpeechEstateKeyboard) with tight RAM limits.
    public static var isAppExtension: Bool {
        Bundle.main.bundlePath.hasSuffix(".appex")
    }

    /// Shared preference: enable Layer 2 acoustic CTC vocabulary boosting in host apps (default: true).
    public static var isCTCBoostEnabled: Bool {
        get {
            if sharedDefaults.object(forKey: ctcEnabledKey) == nil { return true }
            return sharedDefaults.bool(forKey: ctcEnabledKey)
        }
        set {
            sharedDefaults.set(newValue, forKey: ctcEnabledKey)
        }
    }

    /// Shared preference: auto-run Layer 3 server polish after every dictation (default: false — use on-demand ✨ gesture).
    public static var isAutoPolishEnabled: Bool {
        get { sharedDefaults.bool(forKey: autoPolishKey) }
        set { sharedDefaults.set(newValue, forKey: autoPolishKey) }
    }

    public static func fileURL(root: URL? = nil) -> URL {
        let base = root ?? SharedParakeetModelStore.rootDirectory()
        return base.appendingPathComponent(fileName)
    }

    /// Offline fallback seed so domain corrections work even before the first Tailnet sync.
    public static let fallbackSnapshot = SpeechVocabularySnapshot(
        schema: 1,
        updatedAt: "seed",
        replacements: [
            SpeechReplacementRule(id: "seed-grockba", from: "grockba", to: "Grok Bot", source: "seed"),
            SpeechReplacementRule(id: "seed-grockbot", from: "grockbot", to: "Grok Bot", source: "seed"),
            SpeechReplacementRule(id: "seed-grokba", from: "grokba", to: "Grok Bot", source: "seed"),
            SpeechReplacementRule(id: "seed-grock-bot", from: "grock bot", to: "Grok Bot", source: "seed"),
            SpeechReplacementRule(id: "seed-healer", from: "healer", to: "Heeler", source: "seed"),
            SpeechReplacementRule(id: "seed-omarki", from: "omarki", to: "Omarchy", source: "seed"),
            SpeechReplacementRule(id: "seed-oh-marky", from: "oh marky", to: "Omarchy", source: "seed"),
            SpeechReplacementRule(id: "seed-dog-eared", from: "dog eared", to: "Dog-Ear", source: "seed"),
            SpeechReplacementRule(id: "seed-tail-net", from: "tail net", to: "Tailnet", source: "seed"),
            SpeechReplacementRule(id: "seed-super-whisper", from: "super whisper", to: "Superwhisper", source: "seed"),
            SpeechReplacementRule(id: "seed-swift-ui", from: "swift ui", to: "SwiftUI", source: "seed"),
            SpeechReplacementRule(id: "seed-core-ml", from: "core ml", to: "CoreML", source: "seed"),
            SpeechReplacementRule(id: "seed-wk-web-view", from: "wk web view", to: "WKWebView", source: "seed"),
            SpeechReplacementRule(id: "seed-duck-db", from: "duck db", to: "DuckDB", source: "seed"),
            SpeechReplacementRule(id: "seed-hyperland", from: "hyperland", to: "Hyprland", source: "seed"),
        ],
        terms: [
            SpeechVocabTerm(text: "Grok Bot", aliases: ["grockba", "grockbot", "grok bot", "grokba"], weight: 1.4, source: "seed"),
            SpeechVocabTerm(text: "Heeler", aliases: ["healer"], weight: 1.4, source: "seed"),
            SpeechVocabTerm(text: "Omarchy", aliases: ["omarki", "oh marky", "o march"], weight: 1.5, source: "seed"),
            SpeechVocabTerm(text: "Dog-Ear", aliases: ["dog eared", "dog ear"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "Tailnet", aliases: ["tail net"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "Parakeet", aliases: ["para keet"], weight: 1.2, source: "seed"),
            SpeechVocabTerm(text: "FluidAudio", aliases: ["fluid audio"], weight: 1.2, source: "seed"),
            SpeechVocabTerm(text: "Antigravity", aliases: ["anti gravity"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "Superwhisper", aliases: ["super whisper"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "Knowledge Estate", weight: 1.2, source: "seed"),
            SpeechVocabTerm(text: "Speech Estate", weight: 1.2, source: "seed"),
            SpeechVocabTerm(text: "GPT-6.3", aliases: ["gpd 3", "gpt 6.3"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "Astra", weight: 1.2, source: "seed"),
            SpeechVocabTerm(text: "home-compute", aliases: ["home compute"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "drbeast", aliases: ["dr beast"], weight: 1.3, source: "seed"),
            SpeechVocabTerm(text: "jflam", aliases: ["j flam"], weight: 1.3, source: "seed"),
        ],
        estateTerms: []
    )

    /// Load the cached vocabulary from memory or the shared App Group container (never blocks on network).
    public static func loadCached(root: URL? = nil) -> SpeechVocabularySnapshot {
        if root == nil {
            cacheLock.lock()
            if let cached = memoryCache {
                cacheLock.unlock()
                return cached
            }
            cacheLock.unlock()
        }
        let url = fileURL(root: root)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(SpeechVocabularySnapshot.self, from: data) {
            if root == nil {
                cacheLock.lock()
                memoryCache = decoded
                cacheLock.unlock()
            }
            return decoded
        }
        return fallbackSnapshot
    }

    /// Persist a snapshot atomically into the shared App Group container.
    public static func saveCached(_ snapshot: SpeechVocabularySnapshot, root: URL? = nil) {
        let url = fileURL(root: root)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Keep running with in-memory copy if container write fails.
        }
        if root == nil {
            cacheLock.lock()
            memoryCache = snapshot
            cacheLock.unlock()
        }
    }

    /// Layer 1 deterministic replacement pass: word-boundary aware, case-insensitive, longest-match-first.
    public static func applyLayer1(_ text: String, snapshot: SpeechVocabularySnapshot? = nil) -> String {
        guard !text.isEmpty else { return text }
        let snap = snapshot ?? loadCached()
        let rules = snap.replacements
            .filter { !$0.from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.from.count > $1.from.count }
        guard !rules.isEmpty else { return text }

        var output = text
        for rule in rules {
            let escaped = NSRegularExpression.escapedPattern(for: rule.from)
                .replacingOccurrences(of: "\\ ", with: "\\s+")
            let pattern = "(?<![A-Za-z0-9_-])\(escaped)(?![A-Za-z0-9_-])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            let safeTemplate = NSRegularExpression.escapedTemplate(for: rule.to)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: safeTemplate)
        }
        return output
    }

    /// Refresh the shared App Group vocabulary from Knowledge Estate (throttled to 60s unless `force == true`).
    @discardableResult
    public static func syncFromEstate(baseURL: URL = defaultBaseURL, force: Bool = false) async -> SpeechVocabularySnapshot {
        let shouldSkip = cacheLock.withLock { () -> Bool in
            if !force, let last = lastSyncAttempt, Date().timeIntervalSince(last) < 60 {
                return true
            }
            lastSyncAttempt = Date()
            return false
        }
        if shouldSkip { return loadCached() }

        let url = baseURL.appendingPathComponent("api/speech/vocabulary")
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("1", forHTTPHeaderField: "X-Knowledge-Estate")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return loadCached()
            }
            let decoded = try JSONDecoder().decode(SpeechVocabularySnapshot.self, from: data)
            saveCached(decoded)
            return decoded
        } catch {
            return loadCached()
        }
    }

    /// Optimistically save learned correction pairs to the App Group cache AND sync them to Knowledge Estate.
    @discardableResult
    public static func learnCorrections(
        _ pairs: [SpeechCorrectionSuggestion],
        baseURL: URL = defaultBaseURL,
        root: URL? = nil
    ) async -> SpeechVocabularySnapshot {
        let valid = pairs.filter {
            let f = $0.from.trimmingCharacters(in: .whitespacesAndNewlines)
            let t = $0.to.trimmingCharacters(in: .whitespacesAndNewlines)
            return !f.isEmpty && !t.isEmpty && f.lowercased() != t.lowercased()
        }
        guard !valid.isEmpty else { return loadCached(root: root) }

        // Optimistic local update so immediate next dictation already has the rule even offline.
        let current = loadCached(root: root)
        let now = ISO8601DateFormatter().string(from: Date())
        var rules = current.replacements
        var terms = current.terms
        for pair in valid {
            let fKey = pair.from.lowercased()
            let rule = SpeechReplacementRule(
                id: "local-\(UUID().uuidString.prefix(8))",
                from: pair.from,
                to: pair.to,
                source: "learned",
                createdAt: now
            )
            if let idx = rules.firstIndex(where: { $0.from.lowercased() == fKey }) {
                rules[idx] = rule
            } else {
                rules.insert(rule, at: 0)
            }
            let tKey = pair.to.lowercased()
            if let idx = terms.firstIndex(where: { $0.text.lowercased() == tKey }) {
                var aliases = Set(terms[idx].aliases ?? [])
                aliases.insert(fKey)
                terms[idx] = SpeechVocabTerm(
                    text: terms[idx].text,
                    aliases: Array(aliases).sorted(),
                    weight: terms[idx].weight ?? 1.35,
                    source: terms[idx].source ?? "learned"
                )
            } else {
                terms.insert(SpeechVocabTerm(text: pair.to, aliases: [fKey], weight: 1.35, source: "learned"), at: 0)
            }
        }
        let optimistic = SpeechVocabularySnapshot(
            schema: 1,
            updatedAt: now,
            replacements: rules,
            terms: terms,
            estateTerms: current.estateTerms
        )
        saveCached(optimistic, root: root)

        // Push to Estate server if not using a test-only root.
        guard root == nil else { return optimistic }
        struct LearnPayload: Encodable {
            let action = "learn"
            let pairs: [SpeechCorrectionSuggestion]
        }
        if let synced = await postMutation(LearnPayload(pairs: valid), baseURL: baseURL) {
            return synced
        }
        return optimistic
    }

    /// Delete a replacement rule locally and on Knowledge Estate.
    @discardableResult
    public static func deleteRule(id: String, from: String? = nil, baseURL: URL = defaultBaseURL, root: URL? = nil) async -> SpeechVocabularySnapshot {
        let current = loadCached(root: root)
        let filtered = current.replacements.filter { $0.id != id && (from == nil || $0.from.lowercased() != from!.lowercased()) }
        let updated = SpeechVocabularySnapshot(
            schema: 1,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            replacements: filtered,
            terms: current.terms,
            estateTerms: current.estateTerms
        )
        saveCached(updated, root: root)
        guard root == nil else { return updated }
        struct DeletePayload: Encodable {
            let action = "delete_rule"
            let id: String
            let from: String?
        }
        if let synced = await postMutation(DeletePayload(id: id, from: from), baseURL: baseURL) {
            return synced
        }
        return updated
    }

    /// Layer 3 on-demand dictation cleanup via Knowledge Estate (`POST /api/speech/polish`).
    public static func polish(
        text: String,
        rawText: String? = nil,
        context: [String] = [],
        baseURL: URL = defaultBaseURL
    ) async throws -> SpeechPolishResult {
        struct PolishPayload: Encodable {
            let text: String
            let rawText: String?
            let context: [String]
        }
        let url = baseURL.appendingPathComponent("api/speech/polish")
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 14)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Knowledge-Estate")
        req.httpBody = try JSONEncoder().encode(PolishPayload(text: text, rawText: rawText, context: Array(context.suffix(3))))

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "SpeechPolish", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid server response."])
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? "Polish failed (HTTP \(http.statusCode))."
            throw NSError(domain: "SpeechPolish", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return try JSONDecoder().decode(SpeechPolishResult.self, from: data)
    }

    private static func postMutation<T: Encodable>(_ payload: T, baseURL: URL) async -> SpeechVocabularySnapshot? {
        let url = baseURL.appendingPathComponent("api/speech/vocabulary")
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "X-Knowledge-Estate")
        do {
            req.httpBody = try JSONEncoder().encode(payload)
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let decoded = try JSONDecoder().decode(SpeechVocabularySnapshot.self, from: data)
            saveCached(decoded)
            return decoded
        } catch {
            return nil
        }
    }
}

/// Fluid-Voice-style edit diff learner: detects clean 1–3 word substitutions between raw dictated text
/// and the user's edited submitted text while ignoring punctuation tweaks, case-only tweaks, and full rewrites.
public enum TranscriptEditLearner {
    private static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "if", "to", "of", "in", "on", "at", "by", "for", "is", "it",
        "was", "be", "are", "were", "that", "this", "with", "as", "from", "not", "so", "do", "we", "i", "you",
    ]
    private static let edgePunct = CharacterSet(charactersIn: ".,!?;:'\"()[]{}“”‘’")

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: edgePunct) }
            .filter { !$0.isEmpty }
    }

    public static func suggestCorrections(
        raw: String,
        edited: String,
        existingRules: [SpeechReplacementRule] = []
    ) -> [SpeechCorrectionSuggestion] {
        let a = tokenize(raw)
        let b = tokenize(edited)
        guard !a.isEmpty, !b.isEmpty, a.count <= 250, b.count <= 250 else { return [] }

        let m = a.count
        let n = b.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            let ai = a[i].lowercased()
            for j in stride(from: n - 1, through: 0, by: -1) {
                if ai == b[j].lowercased() {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        let existingFroms = Set(existingRules.map { $0.from.lowercased() })
        var suggestions: [SpeechCorrectionSuggestion] = []
        var seen = Set<String>()
        var i = 0
        var j = 0

        while i < m && j < n {
            if a[i].lowercased() == b[j].lowercased() {
                i += 1
                j += 1
                continue
            }
            let startI = i
            let startJ = j
            while i < m && j < n && a[i].lowercased() != b[j].lowercased() {
                if dp[i][j] == 0 {
                    i = m
                    j = n
                    break
                }
                if dp[i + 1][j] >= dp[i][j + 1] {
                    i += 1
                } else {
                    j += 1
                }
            }
            if i < m && j == n {
                i = m
            } else if j < n && i == m {
                j = n
            }
            let fromTokens = Array(a[startI..<i])
            let toTokens = Array(b[startJ..<j])
            if (1...3).contains(fromTokens.count) && (1...3).contains(toTokens.count) {
                let from = fromTokens.joined(separator: " ")
                let to = toTokens.joined(separator: " ")
                let fLow = from.lowercased()
                let tLow = to.lowercased()
                if fLow != tLow,
                   from.count >= 3,
                   to.count >= 2,
                   !(fromTokens.count == 1 && stopWords.contains(fLow)),
                   !existingFroms.contains(fLow),
                   !seen.contains(fLow) {
                    seen.insert(fLow)
                    suggestions.append(SpeechCorrectionSuggestion(from: from, to: to))
                }
            }
        }

        let lcsLen = dp[0][0]
        if Double(lcsLen) / Double(max(m, n)) < 0.45 && suggestions.count > 2 {
            return []
        }
        return Array(suggestions.prefix(4))
    }
}
