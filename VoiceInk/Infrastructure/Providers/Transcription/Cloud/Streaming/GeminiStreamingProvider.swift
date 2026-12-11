import Foundation
import LLMkit

/// Gemini streaming provider wrapping `LLMkit.GeminiStreamingClient`.
final class GeminiStreamingProvider: StreamingTranscriptionProvider {
    private let client = LLMkit.GeminiStreamingClient()
    private let customVocabulary: [String]
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?

    private(set) var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>
    var finalizationEvents: AsyncStream<String>? { client.finalizationEvents }

    init(customVocabulary: [String]) {
        self.customVocabulary = customVocabulary
        var continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation!
        transcriptionEvents = AsyncStream { continuation = $0 }
        eventsContinuation = continuation
    }

    deinit {
        forwardingTask?.cancel()
        eventsContinuation?.finish()
    }

    func connect(model: any TranscriptionModel, language: String?) async throws {
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "Gemini"), !apiKey.isEmpty else {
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
                model: model.name,
                language: language,
                customVocabulary: Array(customVocabulary.prefix(1_000))
            )
        } catch {
            forwardingTask?.cancel()
            forwardingTask = nil
            await client.disconnect()
            throw CloudStreamingProviderSupport.mapError(error)
        }
    }

    func sendAudioChunk(_ data: Data) async throws {
        do {
            try await client.sendAudioChunk(data)
        } catch {
            throw CloudStreamingProviderSupport.mapError(error)
        }
    }

    func commit() async throws {
        do {
            try await client.commit()
        } catch {
            throw CloudStreamingProviderSupport.mapError(error)
        }
    }

    func disconnect() async {
        forwardingTask?.cancel()
        forwardingTask = nil
        await client.disconnect()
        eventsContinuation?.finish()
    }
}
