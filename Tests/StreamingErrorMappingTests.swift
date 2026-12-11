// Standalone offline harness compiling production streaming contracts, shared cloud support,
// StreamingTranscriptionService, and TranscriptionSession without external packages or network.
import Foundation

// MARK: - Minimal Fakes for Standalone Compilation

enum LLMkit {
    enum StreamingTranscriptionEvent: Sendable {
        case sessionStarted
        case partial(text: String)
        case committed(text: String)
        case error(String)
    }
}

enum LLMKitError: Error, LocalizedError, Sendable {
    case missingAPIKey
    case invalidURL(String)
    case unsupportedModel(String)
    case networkError(String)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)
    case noResultReturned
    case encodingError
    case timeout

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "API key is missing or empty."
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .unsupportedModel(let model): return "Unsupported model: \(model)"
        case .networkError(let detail): return "Network error: \(detail)"
        case .httpError(let statusCode, let message): return "HTTP \(statusCode): \(message)"
        case .decodingError(let detail): return "Failed to decode response: \(detail)"
        case .noResultReturned: return "The API returned no usable result."
        case .encodingError: return "Failed to encode request body."
        case .timeout: return "The request timed out."
        }
    }
}

enum ElevenLabsStreamingError: Error {
    case unrecoverable

    var allowsBatchFallback: Bool { false }
}

enum ModelProvider: String {
    case fluidAudio
    case deepgram
    case cartesia
    case elevenLabs
}

protocol TranscriptionModel {
    var name: String { get }
    var displayName: String { get }
    var provider: ModelProvider { get }
}

struct StubTranscriptionModel: TranscriptionModel {
    let name: String
    let displayName: String
    let provider: ModelProvider
}

struct RecordingVocabulary {
    init() {}
}

struct TranscriptionRequestContext {
    var language: String? = "ja"
    var vocabulary: RecordingVocabulary? = nil
    static let currentDefaults = Self()

    func withVocabulary(_ vocabulary: RecordingVocabulary) -> Self {
        var copy = self
        copy.vocabulary = vocabulary
        return copy
    }

    func scoped(to _: any TranscriptionModel) -> Self { self }
}

struct TranscriptionRuntimeConfiguration {
    let model: any TranscriptionModel
    let requestContext = TranscriptionRequestContext()
}

enum VoiceInkEngineError: Error {
    case transcriptionFailed
}

protocol TranscriptionService {
    func transcribe(
        audioURL: URL,
        model: any TranscriptionModel,
        context: TranscriptionRequestContext
    ) async throws -> String
}

final class FluidAudioTranscriptionService {}

enum FluidAudioModelManager {
    static func isNemotronModel(named _: String) -> Bool { false }
    static func isParakeetUnifiedModel(named _: String) -> Bool { false }
}

final class FluidAudioNemotronStreamingProvider: StreamingTranscriptionProvider {
    let transcriptionEvents: AsyncStream<StreamingTranscriptionEvent> = AsyncStream { $0.finish() }
    func connect(model _: any TranscriptionModel, language _: String?) async throws {}
    func sendAudioChunk(_: Data) async throws {}
    func commit() async throws {}
    func disconnect() async {}
}

final class FluidAudioUnifiedStreamingProvider: StreamingTranscriptionProvider {
    let transcriptionEvents: AsyncStream<StreamingTranscriptionEvent> = AsyncStream { $0.finish() }
    init(fluidAudioService _: FluidAudioTranscriptionService) {}
    func connect(model _: any TranscriptionModel, language _: String?) async throws {}
    func sendAudioChunk(_: Data) async throws {}
    func commit() async throws {}
    func disconnect() async {}
}

final class FluidAudioStreamingProvider: StreamingTranscriptionProvider {
    let transcriptionEvents: AsyncStream<StreamingTranscriptionEvent> = AsyncStream { $0.finish() }
    init(fluidAudioService _: FluidAudioTranscriptionService) {}
    func connect(model _: any TranscriptionModel, language _: String?) async throws {}
    func sendAudioChunk(_: Data) async throws {}
    func commit() async throws {}
    func disconnect() async {}
}

struct CloudProviderDescriptor {
    let isStreamingOnly: Bool
    func makeStreamingProvider(vocabulary _: RecordingVocabulary) -> StreamingTranscriptionProvider? { nil }
}

enum CloudProviderRegistry {
    static func provider(for _: ModelProvider) -> CloudProviderDescriptor? {
        CloudProviderDescriptor(isStreamingOnly: false)
    }
}

// MARK: - Test Doubles

final class MockStreamingProvider: StreamingTranscriptionProvider {
    let transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>
    private let continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation
    private let onCommitHandler: ((AsyncStream<StreamingTranscriptionEvent>.Continuation) -> Void)?
    private(set) var commitCallCount = 0

    init(onCommit: ((AsyncStream<StreamingTranscriptionEvent>.Continuation) -> Void)? = nil) {
        let pair = AsyncStream.makeStream(of: StreamingTranscriptionEvent.self)
        transcriptionEvents = pair.stream
        continuation = pair.continuation
        onCommitHandler = onCommit
    }

    func emit(_ event: StreamingTranscriptionEvent) {
        continuation.yield(event)
    }

    func connect(model _: any TranscriptionModel, language _: String?) async throws {}
    func sendAudioChunk(_: Data) async throws {}

    func commit() async throws {
        commitCallCount += 1
        onCommitHandler?(continuation)
    }

    func disconnect() async {
        continuation.finish()
    }
}

final class FakeBatchFallbackService: TranscriptionService {
    let response: String
    private(set) var callCount = 0

    init(response: String) {
        self.response = response
    }

    func transcribe(
        audioURL _: URL,
        model _: any TranscriptionModel,
        context _: TranscriptionRequestContext
    ) async throws -> String {
        callCount += 1
        return response
    }
}

// MARK: - Tests

@main
struct StreamingErrorMappingTests {
    static func main() async throws {
        let repoRoot = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
        try testSharedErrorMapping()
        try await testSharedEventForwarding()
        try testAllNineProvidersUseSharedSupport(repoRoot: repoRoot)
        try await testImmediateFallbackOnCommitErrorEvent()
        try await testImmediateFallbackWhenErrorOccurredDuringStreaming()
        try await testFallbackOnEmptyCommitTimeout()
        try await testPreservesCommittedSegmentsOnTimeout()
        print("ALL PASS StreamingErrorMappingTests")
    }

    private static func testSharedErrorMapping() throws {
        let timeout = CloudStreamingProviderSupport.mapError(LLMKitError.timeout)
        guard case StreamingTranscriptionError.timeout = timeout else {
            fatalError("Expected LLMKitError.timeout to map to StreamingTranscriptionError.timeout, got \(timeout)")
        }

        let missingKey = CloudStreamingProviderSupport.mapError(LLMKitError.missingAPIKey)
        guard case StreamingTranscriptionError.missingAPIKey = missingKey else {
            fatalError("Expected missingAPIKey mapping, got \(missingKey)")
        }

        let httpErr = CloudStreamingProviderSupport.mapError(LLMKitError.httpError(statusCode: 503, message: "unavailable"))
        guard case StreamingTranscriptionError.serverError(let httpMessage) = httpErr, httpMessage == "unavailable" else {
            fatalError("Expected serverError(\"unavailable\"), got \(httpErr)")
        }

        let netErr = CloudStreamingProviderSupport.mapError(LLMKitError.networkError("offline"))
        guard case StreamingTranscriptionError.connectionFailed(let detail) = netErr, detail == "offline" else {
            fatalError("Expected connectionFailed(\"offline\"), got \(netErr)")
        }

        let fallbackErr = CloudStreamingProviderSupport.mapError(LLMKitError.noResultReturned)
        guard case StreamingTranscriptionError.serverError = fallbackErr else {
            fatalError("Expected default LLMKitError to map to serverError, got \(fallbackErr)")
        }

        let passthrough = CloudStreamingProviderSupport.mapError(ElevenLabsStreamingError.unrecoverable)
        precondition(passthrough is ElevenLabsStreamingError, "Non-LLMKitError must pass through unchanged")

        print("PASS shared LLMKitError mapping including .timeout")
    }

    private static func testSharedEventForwarding() async throws {
        let source = AsyncStream.makeStream(of: LLMkit.StreamingTranscriptionEvent.self)
        let target = AsyncStream.makeStream(of: StreamingTranscriptionEvent.self)
        var finished = false

        let task = CloudStreamingProviderSupport.forwardEvents(
            from: source.stream,
            to: target.continuation
        ) {
            finished = true
            target.continuation.finish()
        }

        source.continuation.yield(.sessionStarted)
        source.continuation.yield(.partial(text: "hel"))
        source.continuation.yield(.committed(text: "hello"))
        source.continuation.yield(.error("server boom"))
        source.continuation.finish()

        var received: [String] = []
        for await event in target.stream {
            switch event {
            case .sessionStarted: received.append("started")
            case .partial(let text): received.append("partial:\(text)")
            case .committed(let text): received.append("committed:\(text)")
            case .error(let error):
                guard case StreamingTranscriptionError.serverError(let msg) = error else {
                    fatalError("Expected serverError, got \(error)")
                }
                received.append("error:\(msg)")
            }
        }
        await task.value

        precondition(received == ["started", "partial:hel", "committed:hello", "error:server boom"])
        precondition(finished, "onFinish callback should execute when source stream ends")
        print("PASS shared event forwarding and onFinish hook")
    }

    private static func testAllNineProvidersUseSharedSupport(repoRoot: String) throws {
        let providers = [
            "AssemblyAIStreamingProvider.swift",
            "CartesiaStreamingProvider.swift",
            "DeepgramStreamingProvider.swift",
            "ElevenLabsStreamingProvider.swift",
            "GeminiStreamingProvider.swift",
            "MistralStreamingProvider.swift",
            "SonioxStreamingProvider.swift",
            "SpeechmaticsStreamingProvider.swift",
            "XAIStreamingProvider.swift",
        ]
        let base = URL(fileURLWithPath: repoRoot)
            .appendingPathComponent("VoiceInk/Infrastructure/Providers/Transcription/Cloud/Streaming")

        for filename in providers {
            let content = try String(contentsOf: base.appendingPathComponent(filename), encoding: .utf8)
            precondition(
                content.contains("CloudStreamingProviderSupport.forwardEvents"),
                "\(filename) must use CloudStreamingProviderSupport.forwardEvents"
            )
            precondition(
                content.contains("CloudStreamingProviderSupport.mapError")
                    || content.contains("CloudStreamingProviderSupport.mapLLMKitError"),
                "\(filename) must delegate LLMKitError mapping to CloudStreamingProviderSupport"
            )
            precondition(
                !content.contains("private func startEventForwarding()"),
                "\(filename) should not retain duplicated startEventForwarding()"
            )
        }
        print("PASS all 9 cloud streaming providers delegate to CloudStreamingProviderSupport")
    }

    @MainActor
    private static func testImmediateFallbackOnCommitErrorEvent() async throws {
        let provider = MockStreamingProvider { continuation in
            continuation.yield(.error(StreamingTranscriptionError.serverError("mid-commit failure")))
        }
        // 本番と同じ 10 秒タイムアウトのまま、.error 受信で即座にフォールバックすることを検証する。
        let service = StreamingTranscriptionService(
            providerFactory: { _, _ in provider },
            finalCommitTimeoutNanoseconds: 10_000_000_000
        )
        let fallback = FakeBatchFallbackService(response: "batch-recovered")
        let session = StreamingTranscriptionSession(streamingService: service, fallbackService: fallback)
        let model = StubTranscriptionModel(name: "ink-whisper", displayName: "Cartesia", provider: .cartesia)

        _ = try await session.prepare(
            configuration: TranscriptionRuntimeConfiguration(model: model),
            vocabulary: RecordingVocabulary()
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        let started = Date()
        let result = try await session.transcribe(
            audioURL: URL(fileURLWithPath: "/tmp/dummy.wav"),
            vocabulary: RecordingVocabulary()
        )
        let elapsed = Date().timeIntervalSince(started)

        precondition(result == "batch-recovered", "Expected batch fallback text, got \(result)")
        precondition(fallback.callCount == 1, "Fallback service should be called once")
        precondition(elapsed < 2.0, "Should not wait 10 seconds after .error event; elapsed=\(elapsed)s")
        print("PASS immediate fallback on .error during commit (elapsed=\(String(format: "%.3f", elapsed))s)")
    }

    @MainActor
    private static func testImmediateFallbackWhenErrorOccurredDuringStreaming() async throws {
        let provider = MockStreamingProvider()
        let service = StreamingTranscriptionService(
            providerFactory: { _, _ in provider },
            finalCommitTimeoutNanoseconds: 10_000_000_000
        )
        let fallback = FakeBatchFallbackService(response: "batch-after-stream-error")
        let session = StreamingTranscriptionSession(streamingService: service, fallbackService: fallback)
        let model = StubTranscriptionModel(name: "ink-whisper", displayName: "Cartesia", provider: .cartesia)

        _ = try await session.prepare(
            configuration: TranscriptionRuntimeConfiguration(model: model),
            vocabulary: RecordingVocabulary()
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        provider.emit(.error(StreamingTranscriptionError.connectionFailed("socket closed")))
        try await Task.sleep(nanoseconds: 50_000_000)

        let result = try await session.transcribe(
            audioURL: URL(fileURLWithPath: "/tmp/dummy.wav"),
            vocabulary: RecordingVocabulary()
        )

        precondition(result == "batch-after-stream-error", "Expected batch fallback text, got \(result)")
        precondition(provider.commitCallCount == 0, "Should skip commit when stream already errored")
        precondition(fallback.callCount == 1, "Fallback service should be called once")
        print("PASS immediate fallback when .error occurred during streaming")
    }

    @MainActor
    private static func testFallbackOnEmptyCommitTimeout() async throws {
        let provider = MockStreamingProvider()
        let service = StreamingTranscriptionService(
            providerFactory: { _, _ in provider },
            finalCommitTimeoutNanoseconds: 50_000_000
        )
        let fallback = FakeBatchFallbackService(response: "batch-on-empty-timeout")
        let session = StreamingTranscriptionSession(streamingService: service, fallbackService: fallback)
        let model = StubTranscriptionModel(name: "ink-whisper", displayName: "Cartesia", provider: .cartesia)

        _ = try await session.prepare(
            configuration: TranscriptionRuntimeConfiguration(model: model),
            vocabulary: RecordingVocabulary()
        )
        try await Task.sleep(nanoseconds: 50_000_000)

        let result = try await session.transcribe(
            audioURL: URL(fileURLWithPath: "/tmp/dummy.wav"),
            vocabulary: RecordingVocabulary()
        )

        precondition(result == "batch-on-empty-timeout", "Expected batch fallback on empty timeout, got \(result)")
        precondition(fallback.callCount == 1, "Fallback service should be called once on empty timeout")
        print("PASS fallback on empty final commit timeout")
    }

    @MainActor
    private static func testPreservesCommittedSegmentsOnTimeout() async throws {
        let provider = MockStreamingProvider()
        let service = StreamingTranscriptionService(
            providerFactory: { _, _ in provider },
            finalCommitTimeoutNanoseconds: 50_000_000
        )
        let fallback = FakeBatchFallbackService(response: "should-not-run")
        let session = StreamingTranscriptionSession(streamingService: service, fallbackService: fallback)
        let model = StubTranscriptionModel(name: "ink-whisper", displayName: "Cartesia", provider: .cartesia)

        _ = try await session.prepare(
            configuration: TranscriptionRuntimeConfiguration(model: model),
            vocabulary: RecordingVocabulary()
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        provider.emit(.committed(text: "already committed"))
        try await Task.sleep(nanoseconds: 50_000_000)

        let result = try await session.transcribe(
            audioURL: URL(fileURLWithPath: "/tmp/dummy.wav"),
            vocabulary: RecordingVocabulary()
        )

        precondition(result == "already committed", "Expected committed text to be preserved, got \(result)")
        precondition(fallback.callCount == 0, "Should not fall back when committed segments already exist")
        print("PASS preserves committed segments when final commit times out")
    }
}
