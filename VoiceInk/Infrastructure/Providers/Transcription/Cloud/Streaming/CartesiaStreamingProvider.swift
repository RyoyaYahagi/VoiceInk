import Foundation
import LLMkit

/// Cartesia Ink 2 streaming provider wrapping `LLMkit.CartesiaStreamingClient`.
final class CartesiaStreamingProvider: StreamingTranscriptionProvider {

    private let client = LLMkit.CartesiaStreamingClient()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?
    private var forwardingTask: Task<Void, Never>?
    private let finalizationLock = NSLock()
    private var didRequestFinalization = false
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

    func connect(model: any TranscriptionModel, language _: String?) async throws {
        guard let apiKey = APIKeyManager.shared.getAPIKey(forProvider: "Cartesia"), !apiKey.isEmpty else {
            throw StreamingTranscriptionError.missingAPIKey
        }

        forwardingTask?.cancel()
        setFinalizationRequested(false)
        forwardingTask = CloudStreamingProviderSupport.forwardEvents(
            from: client.transcriptionEvents,
            to: eventsContinuation
        ) { [weak self] in
            guard let self else { return }
            if self.isFinalizationRequested {
                self.eventsContinuation?.yield(.committed(text: ""))
            }
            self.eventsContinuation?.finish()
        }

        do {
            try await client.connect(
                apiKey: apiKey, model: model.name, language: nil,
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
        setFinalizationRequested(true)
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

    // MARK: - Private

    private var isFinalizationRequested: Bool {
        finalizationLock.lock()
        defer { finalizationLock.unlock() }
        return didRequestFinalization
    }

    private func setFinalizationRequested(_ value: Bool) {
        finalizationLock.lock()
        didRequestFinalization = value
        finalizationLock.unlock()
    }
}
