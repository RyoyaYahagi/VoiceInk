import Foundation
import LLMkit

/// Speechmatics streaming provider wrapping `LLMkit.SpeechmaticsStreamingClient`.
final class SpeechmaticsStreamingProvider: StreamingTranscriptionProvider {

    private let client = LLMkit.SpeechmaticsStreamingClient()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?
    private let customVocabulary: [String]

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
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "Speechmatics"), !apiKey.isEmpty else {
            throw StreamingTranscriptionError.missingAPIKey
        }

        forwardingTask?.cancel()
        forwardingTask = CloudStreamingProviderSupport.forwardEvents(
            from: client.transcriptionEvents,
            to: eventsContinuation
        )

        do {
            let operatingPoint = model.name.contains("standard") ? "standard" : "enhanced"
            try await client.connect(
                apiKey: apiKey, model: operatingPoint, language: language, customVocabulary: customVocabulary)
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
