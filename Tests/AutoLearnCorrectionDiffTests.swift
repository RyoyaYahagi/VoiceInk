import Foundation

@main
struct AutoLearnCorrectionDiffTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else { print("FAIL \(message)"); exit(1) }
    }

    static func main() async throws {
        let suite = "VoiceInkMergeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        AutoLearnSettings.registerDefaults(defaults: defaults)
        require(defaults.bool(forKey: AutoLearnSettings.isEnabledKey), "AutoLearn must default to enabled")
        require(defaults.integer(forKey: AutoLearnSettings.minimumCorrectionsKey) == AutoLearnSettings.defaultMinimumCorrections,
                "minimumCorrections default mismatch")
        print("PASS AutoLearnSettings defaults registered")

        let original = "オーケストレーターが準備してからワーカーはディープシークを使って実行して、レビュアーはソルを使います。"
        let pairs = [("ワーカー", "worker"), ("ディープシーク", "deepseek"), ("ソル", "sol")]
        let corrected = pairs.reduce(original) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        let candidates = CorrectionDiffEngine.candidates(from: AutoLearnRevision(original: original, corrected: corrected))
        for (source, destination) in pairs {
            require(candidates.contains { $0.originalText.contains(source) && $0.correctedText.contains(destination) },
                    "Japanese sentence loses \(source) -> \(destination)")
        }
        require(candidates.count == 3, "independent Japanese terms should reach review separately")
        print("PASS all three Japanese transliterations reach review independently")

        let english = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "Please call Prakash Joshi Pages tomorrow.",
            corrected: "Please call Prakash Joshi Pax tomorrow."
        ))
        require(english.count == 1, "English name correction should stay intact")
        require(english[0].originalText.contains("Prakash Joshi Pages"), "original full name context lost")
        require(english[0].correctedText.contains("Prakash Joshi Pax"), "corrected full name context lost")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(original: original, corrected: original)).isEmpty,
                "unchanged Japanese must not create candidates")
        print("PASS English full-name context and unchanged Japanese are preserved")

        let localID = UUID()
        let local = try await AutoLearnLocalReviewer().review([
            .init(candidateID: localID, originalText: "ギットハブ", correctedText: "GitHub"),
            .init(candidateID: UUID(), originalText: "cats", correctedText: "cat")
        ])
        require(local.count == 1 && local[0].candidateID == localID, "local review loses Japanese pair or learns inflection")
        require(local[0].learningAction == .addReplacementOnly, "new review must not add public products to vocabulary")
        require(AutoLearnReviewEligibility.accepts(source: "ギットハブ", destination: "GitHub"),
                "eligible Japanese pair must be accepted")
        require(!AutoLearnReviewEligibility.accepts(source: "cats", destination: "cat"),
                "inflection pair must be rejected")
        print("PASS local Japanese replacement, inflection rejection and eligibility check")

        // Single-character prefix/suffix truncation must be rejected as accidental erase artifacts.
        require(!AutoLearnLocalReviewPolicy.accepts(source: "最後のパーセントって入れる", destination: "最"),
                "leading single-char truncation must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "フェーリングで来た。", destination: "フ"),
                "leading single-char katakana truncation must be rejected")
        require(!AutoLearnLocalReviewPolicy.accepts(source: "テスト", destination: "ト"),
                "trailing single-char truncation must be rejected")
        require(AutoLearnLocalReviewPolicy.accepts(source: "木", destination: "気"),
                "single-char to distinct single-char replacement must remain accepted")
        print("PASS single-char truncation rejection")

        // Full-erase detection on blank snapshot must clear leftover prefix without breaking chat-send recovery.
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最",
            baselineFieldText: "最後のパーセントって入れる"
        ), "single leftover char prefix must be treated as full erase")
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "フ",
            baselineFieldText: "フェーリングで来た。"
        ), "single leftover katakana prefix must be treated as full erase")
        require(AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最後の",
            baselineFieldText: "最後のパーセントって入れる"
        ), "drastically shortened prefix must be treated as full erase")
        require(!AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "明日はGitHubで確認します。",
            baselineFieldText: "明日はギットハブで確認します。"
        ), "chat-send after correction must preserve lastReadableText")
        require(!AutoLearnAXRuntime.shouldDiscardLastReadableTextOnBlank(
            lastReadableText: "最後のパーセントって入れ",
            baselineFieldText: "最後のパーセントって入れる"
        ), "minor trailing trim before send must preserve lastReadableText")
        print("PASS AutoLearnAXRuntime blank full-erase detection")
    }
}
