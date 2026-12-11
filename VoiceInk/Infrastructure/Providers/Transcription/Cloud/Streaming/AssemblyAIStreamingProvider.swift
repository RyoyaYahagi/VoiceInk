import Foundation
import LLMkit

/// AssemblyAI streaming provider with explicit end-of-session finalization.
final class AssemblyAIStreamingProvider: StreamingTranscriptionProvider {

    private let client = LLMkit.AssemblyAIStreamingClient()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?
    private let customVocabulary: [String]

    var finalizationEvents: AsyncStream<String>? { client.finalizationEvents }

    private(set) var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>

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
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "AssemblyAI"), !apiKey.isEmpty else {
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
                customVocabulary: customVocabulary
            )
        } catch {
            forwardingTask?.cancel()
            forwardingTask = nil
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
