import Foundation
import LLMkit

/// ElevenLabs streaming provider wrapping `LLMkit.ElevenLabsStreamingClient`.
final class ElevenLabsStreamingProvider: StreamingTranscriptionProvider {

    private let client = LLMkit.ElevenLabsStreamingClient()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?
    private let customVocabulary: [String]
    private let finalizationContinuation: AsyncStream<String>.Continuation
    let finalizationEvents: AsyncStream<String>?

    private(set) var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>

    init(customVocabulary: [String]) {
        self.customVocabulary = customVocabulary
        let finalization = AsyncStream.makeStream(of: String.self)
        finalizationEvents = finalization.stream
        finalizationContinuation = finalization.continuation
        var continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation!
        transcriptionEvents = AsyncStream { continuation = $0 }
        eventsContinuation = continuation
    }

    deinit {
        forwardingTask?.cancel()
        eventsContinuation?.finish()
        finalizationContinuation.finish()
    }

    func connect(model: any TranscriptionModel, language: String?) async throws {
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "ElevenLabs"), !apiKey.isEmpty else {
            throw StreamingTranscriptionError.missingAPIKey
        }

        forwardingTask?.cancel()
        forwardingTask = CloudStreamingProviderSupport.forwardEvents(
            from: client.transcriptionEvents,
            to: eventsContinuation
        )

        do {
            try await client.connect(
                apiKey: apiKey,
                model: "scribe_v2_realtime",
                language: language,
                customVocabulary: customVocabulary
            )
        } catch {
            forwardingTask?.cancel()
            forwardingTask = nil
            throw mapError(error)
        }
    }

    func sendAudioChunk(_ data: Data) async throws {
        do {
            try await client.sendAudioChunk(data)
        } catch {
            throw mapError(error)
        }
    }

    func commit() async throws {
        do {
            let text = try await client.finalize()
            finalizationContinuation.yield(text)
            finalizationContinuation.finish()
        } catch {
            throw mapError(error)
        }
    }

    func disconnect() async {
        forwardingTask?.cancel()
        forwardingTask = nil
        await client.disconnect()
        eventsContinuation?.finish()
        finalizationContinuation.finish()
    }

    // MARK: - Private

    private func mapError(_ error: Error) -> Error {
        // allowsBatchFallback 判定を維持するため ElevenLabs 固有エラーは変換せずそのまま通す。
        if let streamingError = error as? ElevenLabsStreamingError { return streamingError }
        return CloudStreamingProviderSupport.mapError(error)
    }
}
