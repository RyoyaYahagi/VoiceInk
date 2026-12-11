import AVFoundation
import Foundation
import os

// 上流の VoiceInkEngine.swift との競合を減らすため、ローカル音声ゲート連携と無音破棄・音量判定を分離する。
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

extension AudioFileMetadata {
    /// 録音ファイルの音量（最大と平均）から、音声が入っているかを判定する。
    ///
    /// 最大だけを見ると、キーを押す音のような一発の音を音声と誤判定する。
    /// 平均も見ることで、持続した声がある場合だけ「音声あり」と判断する。
    /// 1 チャンク分だけでしきい値を超えた時点で読み取りを打ち切るため、
    /// 発話のある通常の録音はほぼ即座に終わる。
    /// 判定できない場合は nil を返す。
    static func speechPresence(
        for url: URL,
        thresholdDB: Float
    ) -> (hasSpeech: Bool, peakDB: Float, averageDB: Float)? {
        guard
            let file = try? AVAudioFile(
                forReading: url,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        else { return nil }

        let chunkFrames: AVAudioFrameCount = 16_000
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: chunkFrames
            )
        else { return nil }

        var peak: Float = 0
        var sumSquares: Double = 0
        var sampleCount: Double = 0

        while true {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: chunkFrames)
            } catch {
                break
            }

            let frames = Int(buffer.frameLength)
            guard frames > 0, let channelData = buffer.floatChannelData else { break }

            let channels = Int(buffer.format.channelCount)
            var chunkPeak: Float = 0
            var chunkSumSquares: Double = 0

            for channel in 0..<channels {
                let samples = channelData[channel]
                for index in 0..<frames {
                    let value = samples[index]
                    let magnitude = abs(value)
                    if magnitude > peak { peak = magnitude }
                    if magnitude > chunkPeak { chunkPeak = magnitude }
                    let square = Double(value) * Double(value)
                    sumSquares += square
                    chunkSumSquares += square
                }
            }

            let chunkSampleCount = Double(frames * channels)
            sampleCount += chunkSampleCount

            let chunkPeakDB = 20 * log10(max(chunkPeak, 0.000001))
            let chunkAverageDB = 20 * log10(
                max(Float(sqrt(chunkSumSquares / chunkSampleCount)), 0.000001)
            )
            if chunkPeakDB >= thresholdDB, chunkAverageDB >= thresholdDB {
                return (hasSpeech: true, peakDB: chunkPeakDB, averageDB: chunkAverageDB)
            }
        }

        guard sampleCount > 0 else { return nil }

        let rms = Float(sqrt(sumSquares / sampleCount))
        let peakDB = 20 * log10(max(peak, 0.000001))
        let averageDB = 20 * log10(max(rms, 0.000001))
        return (
            hasSpeech: peakDB >= thresholdDB && averageDB >= thresholdDB,
            peakDB: peakDB,
            averageDB: averageDB
        )
    }
}
