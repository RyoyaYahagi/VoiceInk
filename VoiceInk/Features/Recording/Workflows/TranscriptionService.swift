import Foundation

struct TranscriptionRequestContext {
    let language: String?
    let prompt: String?
    var vocabulary: RecordingVocabulary? = nil

    static var currentDefaults: TranscriptionRequestContext {
        let language = UserDefaults.standard.string(forKey: "SelectedLanguage") ?? "auto"
        return TranscriptionRequestContext(language: language, prompt: nil)
    }

    func withVocabulary(_ vocabulary: RecordingVocabulary) -> TranscriptionRequestContext {
        var context = self
        context.vocabulary = vocabulary
        return context
    }

    func scoped(to model: any TranscriptionModel) -> TranscriptionRequestContext {
        TranscriptionRequestContext(language: language, prompt: nil, vocabulary: vocabulary)
    }
}

struct TranscriptionRuntimeConfiguration {
    let model: any TranscriptionModel
    let requestContext: TranscriptionRequestContext

    static func current(
        model: any TranscriptionModel = LocalHaasSettings.model
    ) -> TranscriptionRuntimeConfiguration {
        TranscriptionRuntimeConfiguration(
            model: model,
            requestContext: .currentDefaults
        )
    }
}

protocol TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel, context: TranscriptionRequestContext) async throws
        -> String
}

extension TranscriptionService {
    func transcribe(audioURL: URL, model: any TranscriptionModel) async throws -> String {
        let context = TranscriptionRequestContext.currentDefaults.scoped(to: model)
        return try await transcribe(audioURL: audioURL, model: model, context: context)
    }
}
