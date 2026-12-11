import Foundation
import os

// 上流の VoiceInkEngine.swift との競合を減らすため、ローカル音声ゲート連携と無音破棄を分離する。
extension VoiceInkEngine {
    /// 録音開始前にローカル音声ゲートを組み立て、途中でキャンセルされていれば破棄して false を返す。
    func attachRecordingSpeechGate(
        output: @escaping (Data) -> Void,
        startID: UUID,
        onCancel: () -> Void
    ) async throws -> Bool {
        recordingState = .starting
        let speechGate = try await RecordingSpeechGate.create(output: output)
        guard activeRecordingStartID == startID, !shouldCancelRecording else {
            onCancel()
            speechGate.cancel()
            return false
        }
        recordingSpeechGate = speechGate
        recorder.onAudioChunk = speechGate.receive
        return true
    }

    /// 録音停止後にローカル VAD の判定完了を待ち、無音または失敗時は録音を破棄して false を返す。
    func drainRecordingSpeechGateIfNeeded(
        stoppingGate: RecordingSpeechGate?,
        stoppingFile: URL?
    ) async -> Bool {
        guard recordingSpeechGate === stoppingGate, recordedFile == stoppingFile,
            recordingState == .transcribing, !shouldCancelRecording else { return false }

        // 発話がない録音をリモート文字起こしへ送らないよう、ローカル VAD だけで判定する。
        if !shouldCancelRecording, let recordedFile, let gate = recordingSpeechGate {
            do {
                let hasSpeech = try await gate.finish()
                guard recordingSpeechGate === gate, self.recordedFile == recordedFile,
                    recordingState == .transcribing, !shouldCancelRecording else { return false }
                if !hasSpeech {
                    await finishSilentRecording(at: recordedFile)
                    return false
                }
            } catch {
                guard recordingSpeechGate === gate, self.recordedFile == recordedFile,
                    recordingState == .transcribing, !shouldCancelRecording else { return false }
                logger.error("Local speech detection failed: \(error, privacy: .public)")
                NotificationManager.shared.showNotification(
                    title: "音声の検出に失敗しました。もう一度録音してください。",
                    type: .error, duration: 7.0
                )
                await finishSilentRecording(at: recordedFile)
                return false
            }
        }
        return true
    }

    func cancelRecordingSpeechGate() {
        recordingSpeechGate?.cancel()
        recordingSpeechGate = nil
    }

    /// 無音の録音を、文字起こしへ渡さずに破棄する。
    func finishSilentRecording(at url: URL) async {
        cancelCurrentSession()
        recorder.onAudioChunk = nil
        try? FileManager.default.removeItem(at: url)
        recordedFile = nil
        partialTranscript = ""
        activeRecordingStartID = nil
        shouldCancelRecording = false
        clearActiveRecordingContext()
        recordingState = .idle
        await cleanupResources()
        await recorderUIManager?.dismissRecorderPanel()
    }
}

