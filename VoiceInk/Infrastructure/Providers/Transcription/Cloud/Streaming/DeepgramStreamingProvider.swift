import Foundation
import LLMkit

/// Deepgram streaming provider wrapping `LLMkit.DeepgramStreamingClient`.
final class DeepgramStreamingProvider: StreamingTranscriptionProvider {

    private let client = LLMkit.DeepgramStreamingClient()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?
    private let customVocabulary: [String]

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
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "Deepgram"), !apiKey.isEmpty else {
            throw StreamingTranscriptionError.missingAPIKey
        }

        let vocabulary = Array(customVocabulary.prefix(100))
        let deepgramLanguage = model.name == "nova-3" && (language == nil || language == "auto")
            ? "multi"
            : language

        forwardingTask?.cancel()
        forwardingTask = CloudStreamingProviderSupport.forwardEvents(
            from: client.transcriptionEvents,
            to: eventsContinuation
        )

        do {
            try await client.connect(
                apiKey: apiKey, model: model.name, language: deepgramLanguage, customVocabulary: vocabulary)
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
