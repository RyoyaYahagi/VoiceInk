#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// AutoLearnReviewProposalStore を単体コンパイルするための最小スタブ。
enum AppPaths {
    static let appSupportFolderName = "VoiceInk"
}

enum AutoLearnSettings {
    struct ReviewerSelection: Equatable, Sendable {
        let configurationID: String
        let legacyConfigurationID: String
    }

    static var reviewerSelection: ReviewerSelection? = nil
    static let legacyApprovalConfigurationID = "legacy-2.21|test"

    static func clampedMinimumCorrections(_ value: Int) -> Int {
        min(max(value, 1), 3)
    }
}

enum AutoLearnLocalReviewPolicy {
    static func fitsLimits(source: String?, destination: String) -> Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func accepts(source: String?, destination: String) -> Bool {
        !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@main
struct StateAndProcessSafetyTests {
    static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() async throws {
        testRecordingStateGuards()
        try await testAutoLearnDismissRollback()
        try await testLocalCLILargeOutputDoesNotDeadlock()
        try await testLocalCLITimeoutForceKillsSigtermIgnoringProcess()
        print("PASS all state and process safety tests")
    }

    private static func testRecordingStateGuards() {
        // パネル非表示時のトグル開始は .idle のみ許可し、進行中パイプラインの上書きを防ぐ。
        require(RecordingState.idle.allowsStartingRecordingWhenPanelHidden, ".idle must allow starting when panel hidden")
        for blockedState: RecordingState in [.starting, .recording, .transcribing, .enhancing, .busy] {
            require(
                !blockedState.allowsStartingRecordingWhenPanelHidden,
                "\(blockedState) must block starting when panel hidden"
            )
        }

        // ハンズフリー判定の元になるアクティブ録音セッション判定を検証。
        require(RecordingState.starting.isActiveRecordingSession, ".starting must be active recording session")
        require(RecordingState.recording.isActiveRecordingSession, ".recording must be active recording session")
        for inactiveState: RecordingState in [.idle, .transcribing, .enhancing, .busy] {
            require(
                !inactiveState.isActiveRecordingSession,
                "\(inactiveState) must not be active recording session"
            )
        }

        // Esc 2 回・Return・AppIntent・無音終了等でパネル非表示 / .idle に遷移した後は
        // ハンズフリー実状態が即座に false となり、次回 hybrid 押下が停止ではなく開始になる。
        var isShortcutPressed = false
        var isPanelVisible = true
        var state: RecordingState = .recording
        let isHandsFree = { !isShortcutPressed && isPanelVisible && state.isActiveRecordingSession }

        require(isHandsFree(), "active visible recording without held key must be hands-free")
        isPanelVisible = false
        state = .idle
        require(!isHandsFree(), "external dismissal must immediately clear hands-free state")
        require(state.allowsStartingRecordingWhenPanelHidden, "next hybrid press after dismissal must start recording")
        print("PASS recording state guards and hands-free state synchronization")
    }

    private static func testAutoLearnDismissRollback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voiceink-dismiss-test-\(UUID().uuidString)")
        let proposalsDir = root.appendingPathComponent("proposals", isDirectory: true)
        let dismissedDir = root.appendingPathComponent("dismissed", isDirectory: true)
        try FileManager.default.createDirectory(at: proposalsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dismissedDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: proposalsDir.path)
            try? FileManager.default.removeItem(at: root)
        }

        let proposalsURL = proposalsDir.appendingPathComponent("auto-learn-suggestions.json")
        let dismissedURL = dismissedDir.appendingPathComponent("auto-learn-dismissed-corrections.json")
        let store = AutoLearnReviewProposalStore(fileURL: proposalsURL, dismissedPairsFileURL: dismissedURL)

        let candidateID = UUID()
        let candidate = AutoLearnReviewCandidate(
            candidateID: candidateID,
            originalText: "おんせい にゅうりょく",
            correctedText: "音声入力"
        )
        let decision = AutoLearnReviewDecision(
            candidateID: candidateID,
            learningAction: .addReplacementOnly,
            incorrectTextToReplace: "おんせい",
            correctedVocabularyTerm: "音声"
        )

        let added = try await store.update(
            decisions: [decision],
            candidates: [candidate],
            minimumCorrections: 1,
            eligibleDecisions: [decision],
            reviewerSelection: nil
        )
        require(added == 1, "expected 1 suggestion to be created")
        let before = try await store.all()
        require(before.count == 1, "expected 1 suggestion before dismiss")

        // dismissedPairsFileURL への書き込みは成功させつつ、proposalsURL 側の保存だけ失敗させる。
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: proposalsDir.path)

        var didThrow = false
        do {
            try await store.dismiss(before[0])
        } catch {
            didThrow = true
        }
        require(didThrow, "dismiss must throw when saving suggestions fails")

        let afterFailure = try await store.all()
        require(afterFailure == before, "in-memory suggestions must roll back when dismiss save fails")

        if FileManager.default.fileExists(atPath: dismissedURL.path) {
            let persistedDismissed = try JSONDecoder().decode([String].self, from: Data(contentsOf: dismissedURL))
            require(persistedDismissed.isEmpty, "dismissedPairs file must roll back to empty when save fails")
        }
        print("PASS AutoLearnReviewProposalStore.dismiss rolls back memory and disk on save failure")
    }

    private static func testLocalCLILargeOutputDoesNotDeadlock() async throws {
        let service = LocalCLIService()
        // OS パイプバッファ（64KB）を超える 128KB の stdout / stderr を同時に出力してもデッドロックしないこと。
        let command = "head -c 131072 /dev/zero | tr '\\0' 'A'; head -c 131072 /dev/zero | tr '\\0' 'B' >&2"
        let output = try await service.executeCommand(
            commandTemplate: command,
            systemPrompt: "sys",
            userPrompt: "usr",
            fullPrompt: "full",
            timeout: 5
        )
        require(output.count == 131_072, "expected 131072 bytes of stdout, got \(output.count)")
        require(output.allSatisfy { $0 == "A" }, "stdout content must remain intact")
        print("PASS LocalCLIService drains >64KB stdout/stderr without pipe deadlock")
    }

    private static func testLocalCLITimeoutForceKillsSigtermIgnoringProcess() async throws {
        let service = LocalCLIService()
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceink-sigterm-test-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        // SIGTERM を無視するシェルプロセスがタイムアウト後に SIGKILL で確実に終了されること。
        let command = "trap '' TERM; echo $$ > '\(pidFile.path)'; while true; do sleep 1; done"
        let startedAt = Date()
        var timedOut = false
        do {
            _ = try await service.executeCommand(
                commandTemplate: command,
                systemPrompt: "sys",
                userPrompt: "usr",
                fullPrompt: "full",
                timeout: 0.5,
                killGracePeriod: 0.5
            )
        } catch LocalCLIError.timeout {
            timedOut = true
        }
        let elapsed = Date().timeIntervalSince(startedAt)

        require(timedOut, "expected LocalCLIError.timeout for SIGTERM-ignoring command")
        require(elapsed < 5.0, "SIGKILL fallback took too long: \(elapsed)s")

        if let pidString = try? String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let pid = Int32(pidString)
        {
            require(kill(pid, 0) != 0, "SIGTERM-ignoring process \(pid) must not survive SIGKILL fallback")
        }
        print("PASS LocalCLIService force-kills SIGTERM-ignoring process with SIGKILL fallback")
    }
}
