import Foundation
import XCTest
@testable import ParakeetASR

final class SpeechVocabularyTests: XCTestCase {
    func testLayer1DeterministicReplacementsRespectBoundaries() {
        let snapshot = SpeechVocabularySnapshot(
            schema: 1,
            updatedAt: "test",
            replacements: [
                SpeechReplacementRule(id: "1", from: "grockba", to: "Grok Bot", source: "seed"),
                SpeechReplacementRule(id: "2", from: "healer", to: "Heeler", source: "seed"),
                SpeechReplacementRule(id: "3", from: "dog eared", to: "Dog-Ear", source: "seed"),
            ],
            terms: [],
            estateTerms: []
        )

        let out = SpeechVocabularyStore.applyLayer1(
            "Ask grockba about the dog eared edition inside healer while faithhealer stays intact.",
            snapshot: snapshot
        )
        XCTAssertEqual(
            out,
            "Ask Grok Bot about the Dog-Ear edition inside Heeler while faithhealer stays intact."
        )
    }

    func testTranscriptEditLearnerDetectsSubstitutionsIncludingTrailingWord() {
        let suggestions = TranscriptEditLearner.suggestCorrections(
            raw: "Ask grockba to search X about GPD 3 Astra on omarki.",
            edited: "Ask Grok Bot to search X about GPT-6.3 Astra on Omarchy."
        )
        XCTAssertEqual(
            suggestions,
            [
                SpeechCorrectionSuggestion(from: "grockba", to: "Grok Bot"),
                SpeechCorrectionSuggestion(from: "GPD 3", to: "GPT-6.3"),
                SpeechCorrectionSuggestion(from: "omarki", to: "Omarchy"),
            ]
        )
    }

    func testTranscriptEditLearnerIgnoresFullRewritesAndExistingRules() {
        let rewrite = TranscriptEditLearner.suggestCorrections(
            raw: "hello world foo bar baz",
            edited: "completely unrelated sentence here today"
        )
        XCTAssertTrue(rewrite.isEmpty)

        let existing = [SpeechReplacementRule(id: "1", from: "grockba", to: "Grok Bot", source: "seed")]
        let filtered = TranscriptEditLearner.suggestCorrections(
            raw: "Ask grockba about omarki",
            edited: "Ask Grok Bot about Omarchy",
            existingRules: existing
        )
        XCTAssertEqual(filtered, [SpeechCorrectionSuggestion(from: "omarki", to: "Omarchy")])
    }

    func testLocalLearnCorrectionsPersistsToTempRoot() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ke-vocab-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let updated = await SpeechVocabularyStore.learnCorrections(
            [SpeechCorrectionSuggestion(from: "dwar kesh", to: "Dwarkesh")],
            root: dir
        )
        XCTAssertTrue(updated.replacements.contains(where: { $0.from == "dwar kesh" && $0.to == "Dwarkesh" }))
        XCTAssertTrue(updated.terms.contains(where: { $0.text == "Dwarkesh" && ($0.aliases?.contains("dwar kesh") ?? false) }))

        let reloaded = SpeechVocabularyStore.loadCached(root: dir)
        XCTAssertTrue(reloaded.replacements.contains(where: { $0.from == "dwar kesh" && $0.to == "Dwarkesh" }))
    }
}
