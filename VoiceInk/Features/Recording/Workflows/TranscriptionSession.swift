import Foundation

@MainActor
protocol TranscriptionSession: AnyObject {
    func prepare(
        configuration: TranscriptionRuntimeConfiguration,
        vocabulary: RecordingVocabulary
    ) async throws -> ((Data) -> Void)?

    func transcribe(audioURL: URL, vocabulary: RecordingVocabulary) async throws -> String

    func cancel()
}

@MainActor
final class FileTranscriptionSession: TranscriptionSession {
    private let service: TranscriptionService
    private var model: (any TranscriptionModel)?
    private var context: TranscriptionRequestContext = .currentDefaults

    init(service: TranscriptionService) {
        self.service = service
    }

    func prepare(
        configuration: TranscriptionRuntimeConfiguration,
        vocabulary: RecordingVocabulary
    ) async throws -> ((Data) -> Void)? {
        self.model = configuration.model
        self.context = configuration.requestContext.withVocabulary(vocabulary).scoped(to: configuration.model)
        return nil
    }

    func transcribe(audioURL: URL, vocabulary: RecordingVocabulary) async throws -> String {
        guard let model else {
            throw VoiceInkEngineError.transcriptionFailed
        }
        return try await service.transcribe(
            audioURL: audioURL, model: model, context: context.withVocabulary(vocabulary)
        )
    }

    func cancel() {}
}
