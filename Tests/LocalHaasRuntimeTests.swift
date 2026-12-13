import Foundation

final class OfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

final class CancelledDownloadProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)) }
    override func stopLoading() {}
}

@main
struct LocalHaasRuntimeTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("haas-unit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("verified model".utf8)
        let url = root.appendingPathComponent("model.bin")
        try bytes.write(to: url)
        let file = LocalHaasModelFile(path: "model.bin", url: URL(string: "https://example.invalid/model")!,
            size: Int64(bytes.count), sha256: try LocalHaasModelStore.sha256(url))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        let offline = URLSession(configuration: config)
        let store = LocalHaasModelStore(root: root, files: [file], session: offline)
        var ready = await store.isReady()
        precondition(!ready, "Uncommitted files must not be marked ready")
        try await store.install { _, _ in }
        ready = await store.isReady()
        precondition(ready)
        try Data(repeating: 1, count: bytes.count).write(to: url)
        do {
            try await store.install { _, _ in }
            fatalError("Corrupted model must not be accepted")
        } catch { print("PASS: SHA mismatch requires replacement; offline replacement fails safely") }
        let invalid = LocalHaasModelFile(path: "../escape", url: file.url, size: 1, sha256: "bad")
        do {
            try await LocalHaasModelStore(root: root, files: [invalid], session: offline).install { _, _ in }
            fatalError("Traversal must be rejected")
        } catch LocalHaasError.invalidDownload { print("PASS: unsafe model path rejected") }
        print("PASS: verified local files install without network; completion marker required")

        // URLSession reports a cancelled download as URLError, not Swift CancellationError.
        let fixtureRuntime = root.appendingPathComponent("runtime")
        let fixturePython = fixtureRuntime.appendingPathComponent("python/bin")
        try FileManager.default.createDirectory(at: fixturePython, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixturePython.appendingPathComponent("python3.13"),
            withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        try Data().write(to: fixtureRuntime.appendingPathComponent("libspeech.4.dylib"))
        try JSONEncoder().encode([file]).write(to: fixtureRuntime.appendingPathComponent("models.json"))
        let cancellationConfig = URLSessionConfiguration.ephemeral
        cancellationConfig.protocolClasses = [CancelledDownloadProtocol.self]
        let cancellationRuntime = LocalHaasRuntime(runtimeURL: fixtureRuntime,
            modelsURL: root.appendingPathComponent("cancelled-download"),
            session: URLSession(configuration: cancellationConfig))
        do {
            try await cancellationRuntime.prepare()
            fatalError("Cancelled download must fail")
        } catch let error as URLError where error.code == .cancelled {}
        precondition(cancellationRuntime.errorMessage == "ダウンロードを中止しました。再試行できます。",
            "Cancelled URLSession download must show the Japanese retry guidance")
        precondition(!cancellationRuntime.isDownloading && !cancellationRuntime.isReady)
        print("PASS: cancelled URLSession download shows retry guidance and clears busy state")

        let ticket = LocalHaasProcess()
        let cancel = Task {
            try await ticket.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                output: root.appendingPathComponent("cancel.json"), timeout: 60)
        }
        cancel.cancel()
        do { _ = try await cancel.value; fatalError("Cancelled process must fail") }
        catch is CancellationError { print("PASS: cancellation before launch") }
        do {
            _ = try await LocalHaasProcess().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                output: root.appendingPathComponent("timeout.json"), timeout: 1)
            fatalError("Timeout must fail")
        } catch let error as URLError where error.code == .timedOut { print("PASS: child process timeout") }

        let running = LocalHaasProcess()
        let inFlight = Task {
            try await running.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                output: root.appendingPathComponent("running.json"), timeout: 60)
        }
        let other = Task {
            try await LocalHaasProcess().run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["0.3"],
                output: root.appendingPathComponent("other.json"), timeout: 60)
        }
        try await Task.sleep(for: .milliseconds(150))
        inFlight.cancel()
        do { _ = try await inFlight.value; fatalError("In-flight cancellation must fail") }
        catch is CancellationError { print("PASS: cancellation during execution") }
        _ = try await other.value
        print("PASS: cancelling a request leaves an independent request running")


        // Verify LocalHaasProgressTracker ETA smoothing & formatting
        var tracker = LocalHaasProgressTracker()
        let p1 = tracker.recordChunk(
            chunkIndex: 1, chunkCount: 4,
            processedSec: 25.0, totalSec: 100.0,
            elapsedSec: 5.0, chunkText: "前半"
        )
        precondition(p1.isLongAudio && p1.percentCompleted == 25)
        precondition(p1.estimatedRemainingSeconds != nil && abs((p1.estimatedRemainingSeconds ?? 0) - 15.0) < 0.5)
        precondition(p1.formattedRemainingShort == "残 約15秒")
        precondition(p1.formattedRemainingCompact == "~15s")
        let p2 = tracker.recordChunk(
            chunkIndex: 2, chunkCount: 4,
            processedSec: 50.0, totalSec: 100.0,
            elapsedSec: 15.0, chunkText: "後半"
        )
        precondition(p2.percentCompleted == 50)
        precondition(tracker.joinedPartialText == "前半後半")
        print("PASS: progress tracker computes smoothed ETA and accumulates chunk text")

        // Verify LocalHaasWorker streams progress events and recovers partial text on mid-stream crash
        let fakeWorkerScript = root.appendingPathComponent("fake_progress_worker.py")
        let fakeScriptBody = """
import json, sys
for line in sys.stdin:
    req = json.loads(line)
    audio = req["audio"]
    rid = req["id"]
    if audio.endswith("ok.wav"):
        print(json.dumps({"id": rid, "type": "progress", "chunk_index": 1, "chunk_count": 2, "processed_sec": 25.0, "total_sec": 50.0, "elapsed_sec": 2.0, "chunk_text": "一段落"}, ensure_ascii=False), flush=True)
        print(json.dumps({"id": rid, "type": "progress", "chunk_index": 2, "chunk_count": 2, "processed_sec": 50.0, "total_sec": 50.0, "elapsed_sec": 4.0, "chunk_text": "二段落"}, ensure_ascii=False), flush=True)
        print(json.dumps({"id": rid, "text": "一段落二段落。", "punctuation": "applied"}, ensure_ascii=False), flush=True)
    elif audio.endswith("crash.wav"):
        print(json.dumps({"id": rid, "type": "progress", "chunk_index": 1, "chunk_count": 3, "processed_sec": 25.0, "total_sec": 75.0, "elapsed_sec": 2.0, "chunk_text": "途中までの結果"}, ensure_ascii=False), flush=True)
        sys.exit(1)
"""
        try fakeScriptBody.write(to: fakeWorkerScript, atomically: true, encoding: .utf8)
        let progressWorker = LocalHaasWorker(
            executable: URL(fileURLWithPath: "/usr/bin/python3"),
            scriptURL: fakeWorkerScript,
            modelsURL: root,
            warmGracePeriod: .seconds(5),
            workerIdleTimeoutSeconds: 10
        )
        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            var items: [TranscriptionProgress] = []
            func append(_ p: TranscriptionProgress) { lock.lock(); items.append(p); lock.unlock() }
        }
        let box = ProgressBox()
        let okData = try await progressWorker.transcribe(
            audioURL: root.appendingPathComponent("ok.wav"),
            timeout: 10,
            onProgress: { box.append($0) }
        )
        precondition(box.items.count == 2 && box.items[0].percentCompleted == 50 && box.items[1].percentCompleted == 100)
        precondition(String(data: okData, encoding: .utf8)?.contains("一段落二段落。") == true)
        print("PASS: worker streams progress events before returning final result")

        do {
            _ = try await progressWorker.transcribe(
                audioURL: root.appendingPathComponent("crash.wav"),
                timeout: 10
            )
            fatalError("Mid-stream crash must throw partialTranscriptionFailed")
        } catch let LocalHaasError.partialTranscriptionFailed(partialText, completed, total, _) {
            precondition(partialText == "途中までの結果" && completed == 1 && total == 3)
            print("PASS: mid-stream worker crash preserves received partial text")
        }
        await progressWorker.shutdown()

        if CommandLine.arguments.count >= 4 {
            let runtimePath = URL(fileURLWithPath: CommandLine.arguments[1])
            let models = URL(fileURLWithPath: CommandLine.arguments[2])
            let audio = URL(fileURLWithPath: CommandLine.arguments[3])
            let runtime = LocalHaasRuntime(runtimeURL: runtimePath, modelsURL: models)
            try await runtime.prepare()
            let service = LocalHaasTranscriptionService(localRuntime: { runtime })
            let text = try await service.transcribe(audioURL: audio, model: LocalHaasSettings.model,
                context: TranscriptionRequestContext(language: "auto", prompt: nil), timeout: 120)
            precondition(text.contains("会議") && (text.contains("。") || text.contains("、")))
            print("PASS: first download + bundled recognition: \(text)")
            let restarted = LocalHaasRuntime(runtimeURL: runtimePath, modelsURL: models, session: offline)
            try await restarted.prepare()
            let offlineService = LocalHaasTranscriptionService(localRuntime: { restarted })
            let result = try await offlineService.transcribe(audioURL: audio, model: LocalHaasSettings.model,
                context: TranscriptionRequestContext(language: "auto", prompt: nil), timeout: 120)
            precondition(result.contains("会議"))
            print("PASS: fresh runtime restarts offline without a download: \(result)")
        }
    }
}
