import Foundation

// 上流の TranscriptionServiceRegistry.swift の差分を抑えるため、
// 利用量記録とクラウド失敗時のローカル Whisper 復旧ロジックを別ファイルへ分離する。
extension TranscriptionServiceRegistry {
    /// 録音ごとに利用量を 1 件記録し、クラウド失敗時はローカル Whisper で復旧する。
    /// ユーザーがキャンセルした録音は復旧しない。
    func transcribeRecording(
        audioURL: URL, configuration: TranscriptionRuntimeConfiguration,
        session: TranscriptionSession?, vocabulary: RecordingVocabulary, shouldCancel: () -> Bool
    ) async throws -> (text: String, modelName: String) {
        let model = configuration.model
        let duration = await AudioFileMetadata.duration(for: audioURL)
        func checkCancellation() throws {
            try Task.checkCancellation()
            if shouldCancel() { throw CancellationError() }
        }
        try checkCancellation()
        do {
            let text: String
            if let session {
                text = try await session.transcribe(audioURL: audioURL, vocabulary: vocabulary)
            } else {
                text = try await transcribe(
                    audioURL: audioURL, model: model,
                    context: configuration.requestContext.withVocabulary(vocabulary)
                )
            }
            try checkCancellation()
            ProviderUsageStore.shared.record(provider: model.provider.rawValue, seconds: duration)
            return (text, model.displayName)
        } catch {
            let canceled = shouldCancel() || Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            ProviderUsageStore.shared.record(
                provider: model.provider.rawValue, seconds: duration, failed: !canceled, canceled: canceled
            )
            if canceled { throw CancellationError() }
            guard LocalRecoverySettings.isEnabled, LocalRecoverySettings.isCloud(model.provider) else { throw error }
            let language = configuration.requestContext.language?
                .replacingOccurrences(of: "_", with: "-").lowercased()
                .split(separator: "-").first.map(String.init)
            let selectedName = UserDefaults.standard.string(forKey: LocalRecoverySettings.modelKey) ?? ""
            let available = (modelProvider?.availableModels ?? []).filter {
                FileManager.default.fileExists(atPath: $0.url.path)
                    && (!$0.name.hasSuffix(".en") || language == "en")
            }.sorted { $0.name < $1.name }
            guard let file = selectedName.isEmpty ? available.first : available.first(where: { $0.name == selectedName }) else {
                NotificationManager.shared.showNotification(
                    title: "ローカル復旧用の対応モデルがありません。AI Models から Whisper モデルを追加してください。",
                    type: .warning, duration: 7
                )
                throw error
            }
            try checkCancellation()
            session?.cancel()
            NotificationManager.shared.showNotification(
                title: "クラウド処理に失敗したため、Mac 内の \(file.name) で再処理します。",
                type: .warning, duration: 5
            )
            let localModel = ImportedWhisperModel(fileBaseName: file.name)
            do {
                let text = try await localTranscriptionService.transcribe(
                    audioURL: audioURL, model: localModel,
                    context: TranscriptionRequestContext(
                        language: language, prompt: configuration.requestContext.prompt, vocabulary: vocabulary
                    )
                )
                try checkCancellation()
                ProviderUsageStore.shared.record(provider: ModelProvider.whisper.rawValue, seconds: duration)
                return (text, "\(file.name) (local recovery)")
            } catch {
                let canceled = shouldCancel() || Task.isCancelled || error is CancellationError
                ProviderUsageStore.shared.record(
                    provider: ModelProvider.whisper.rawValue, seconds: duration, failed: !canceled, canceled: canceled
                )
                throw error
            }
        }
    }
}
