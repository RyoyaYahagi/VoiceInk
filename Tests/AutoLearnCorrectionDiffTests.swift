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

        // Cross-message unrelated replacements (real-world chat send + next message cases) must be rejected.
        let example1Original = "大丈夫、そうだった。あと、入力文字起こしした文章と、私が訂正した記録って残ってるんでしたっけ？諸々"
        let example1Candidate = "これって voiceink"
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example1Original,
            corrected: example1Candidate
        )).isEmpty, "example 1 cross-message replacement must not produce candidates")
        let example1Review = try await AutoLearnLocalReviewer().review([
            .init(candidateID: UUID(), originalText: example1Original, correctedText: example1Candidate)
        ])
        require(example1Review.isEmpty, "example 1 cross-message replacement must be rejected by local reviewer")

        let example2Original = "これって voiceinkのforkから外れて新規レポでもいいのかな"
        let example2Candidate = "じゃあそうしたい　改名するとしたら"
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example2Original,
            corrected: example2Candidate
        )).isEmpty, "example 2 cross-message replacement must not produce candidates")
        let example2Review = try await AutoLearnLocalReviewer().review([
            .init(candidateID: UUID(), originalText: example2Original, correctedText: example2Candidate)
        ])
        require(example2Review.isEmpty, "example 2 cross-message replacement must be rejected by local reviewer")

        // Unrelated sentences sharing an accidental single particle must also be rejected.
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "これは昨日話したプロジェクトの進捗報告です",
            corrected: "明日の会議は午後からに変更してください"
        )).isEmpty, "unrelated sentences sharing a single particle must not produce candidates")
        require(CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: example2Original,
            corrected: "じゃあそうしたい　改名するとしたら？あとautolearnが変かも"
        )).isEmpty, "full unrelated sentence replacement must not produce candidates")

        // Legitimate standalone short proper-noun replacement must still be accepted.
        let standaloneProperNoun = CorrectionDiffEngine.candidates(from: AutoLearnRevision(
            original: "プラカシュ ジョシ ペイジズ",
            corrected: "Prakash Joshi Pax"
        ))
        require(standaloneProperNoun.count == 1, "standalone short proper-noun replacement must remain accepted")
        print("PASS cross-message unrelated replacement rejection")

        // Once a chat field goes blank (send), subsequent messages must not overwrite the session.
        var unchangedSend = AutoLearnAXRuntime.SnapshotState(baselineFieldText: example1Original)
        require(unchangedSend.recordObservedFieldText(""), "first blank observation must lock snapshot")
        require(!unchangedSend.recordObservedFieldText(example1Candidate), "post-blank text must not unlock snapshot")
        require(unchangedSend.lastReadableText == example1Original, "post-blank message must not overwrite lastReadableText")
        let unchangedResolved = unchangedSend.resolveFinalFieldText(currentFieldText: example1Candidate)
        require(unchangedResolved?.text == example1Original, "final snapshot after send must stay at baseline, not next message")

        // Chat send after a real correction must preserve the edited text and ignore later messages.
        var editedSend = AutoLearnAXRuntime.SnapshotState(baselineFieldText: "明日はギットハブで確認します。")
        require(!editedSend.recordObservedFieldText("明日はGitHubで確認します。"), "non-blank edit must not lock snapshot")
        require(editedSend.recordObservedFieldText(""), "send clearing field must lock snapshot")
        require(!editedSend.recordObservedFieldText(example2Candidate), "subsequent message after edited send must be ignored")
        let editedResolved = editedSend.resolveFinalFieldText(currentFieldText: example2Candidate)
        require(editedResolved?.text == "明日はGitHubで確認します。", "edited text before send must be preserved across later input")

        // Full erase followed by a new message must stay discarded instead of learning the new message.
        var erasedThenTyped = AutoLearnAXRuntime.SnapshotState(baselineFieldText: "最後のパーセントって入れる")
        _ = erasedThenTyped.recordObservedFieldText("最")
        require(erasedThenTyped.recordObservedFieldText(""), "blank after full erase must lock snapshot")
        _ = erasedThenTyped.recordObservedFieldText(example1Candidate)
        let erasedResolved = erasedThenTyped.resolveFinalFieldText(currentFieldText: example1Candidate)
        require(erasedResolved?.text == "", "full erase followed by next message must remain discarded")
        print("PASS AutoLearnAXRuntime post-blank snapshot locking")
    }
}
