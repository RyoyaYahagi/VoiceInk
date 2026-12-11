import Foundation
#if canImport(LLMkit)
import LLMkit
#endif

enum CloudStreamingProviderSupport {
    /// 全クラウドプロバイダで同一のイベント変換・転送処理を重複させず、終了時フックだけ差分として受け取る。
    static func forwardEvents(
        from source: AsyncStream<LLMkit.StreamingTranscriptionEvent>,
        to continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?,
        onFinish: (() -> Void)? = nil
    ) -> Task<Void, Never> {
        Task {
            defer { onFinish?() }
            for await event in source {
                continuation?.yield(mapEvent(event))
            }
        }
    }

    static func mapEvent(_ event: LLMkit.StreamingTranscriptionEvent) -> StreamingTranscriptionEvent {
        switch event {
        case .sessionStarted:
            return .sessionStarted
        case .partial(let text):
            return .partial(text: text)
        case .committed(let text):
            return .committed(text: text)
        case .error(let message):
            return .error(StreamingTranscriptionError.serverError(message))
        }
    }

    /// 全プロバイダで LLMKitError.timeout を含むエラー分類を揃え、個別実装の抜け漏れを防ぐ。
    static func mapError(_ error: Error) -> Error {
        guard let llmError = error as? LLMKitError else { return error }
        return mapLLMKitError(llmError)
    }

    static func mapLLMKitError(_ llmError: LLMKitError) -> StreamingTranscriptionError {
        switch llmError {
        case .missingAPIKey:
            return .missingAPIKey
        case .httpError(_, let message):
            return .serverError(message)
        case .networkError(let detail):
            return .connectionFailed(detail)
        case .timeout:
            return .timeout
        default:
            return .serverError(llmError.localizedDescription)
        }
    }
}
