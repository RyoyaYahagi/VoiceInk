import Foundation
import whisper

/// Per-recording local Silero VAD. All inference and mutable state stay on one queue.
/// Input/output: signed 16-bit little-endian PCM, 16 kHz, mono.
final class RecordingSpeechGate: @unchecked Sendable {
    enum DetectionError: Error { case modelUnavailable, inferenceFailed }

    // Owns a freshly initialized C context so cancelled or superseded preload tasks never leak it.
    private final class ManagedVADContext: @unchecked Sendable {
        private var pointer: OpaquePointer?

        init(_ pointer: OpaquePointer) {
            self.pointer = pointer
        }

        func takePointer() -> OpaquePointer? {
            defer { pointer = nil }
            return pointer
        }

        deinit {
            if let pointer {
                whisper_vad_free(pointer)
            }
        }
    }

    // Keeps at most one unused Silero VAD instance ready so recording start avoids disk/init
    // latency without risking RNN hidden-state carryover between recordings.
    private actor ContextPool {
        private var ready: ManagedVADContext?
        private var loadingTask: Task<ManagedVADContext, Error>?
        private var isShutDown = false

        func preload() {
            guard !isShutDown, ready == nil, loadingTask == nil else { return }
            startBackgroundPreload()
        }

        func acquire() async throws -> OpaquePointer {
            if let ready {
                self.ready = nil
                startBackgroundPreload()
                if let pointer = ready.takePointer() {
                    return pointer
                }
            }

            let task: Task<ManagedVADContext, Error>
            if let existing = loadingTask {
                loadingTask = nil
                task = existing
            } else {
                task = makeLoadTask(priority: .userInitiated)
            }

            let managed = try await task.value
            if !isShutDown, ready == nil, loadingTask == nil {
                startBackgroundPreload()
            }
            guard let pointer = managed.takePointer() else {
                throw DetectionError.modelUnavailable
            }
            return pointer
        }

        func shutdown() async {
            // Wait for any in-flight whisper C init and free pooled contexts before process exit
            // runs ggml C++ static destructors (concurrent init/free during exit triggers SIGABRT).
            isShutDown = true
            let inFlight = loadingTask
            loadingTask = nil
            if let pointer = ready?.takePointer() {
                whisper_vad_free(pointer)
            }
            ready = nil
            if let inFlight {
                let loaded = try? await inFlight.value
                if let pointer = loaded?.takePointer() {
                    whisper_vad_free(pointer)
                }
            }
        }

        private func startBackgroundPreload() {
            guard !isShutDown else { return }
            let task = makeLoadTask(priority: .utility)
            loadingTask = task
            Task { [weak self] in
                let loaded = try? await task.value
                await self?.storePreloaded(loaded, for: task)
            }
        }

        private func storePreloaded(_ managed: ManagedVADContext?, for task: Task<ManagedVADContext, Error>) {
            // Ignore completions for tasks already claimed by `acquire()` or drained by `shutdown()`.
            guard !isShutDown, loadingTask == task else { return }
            loadingTask = nil
            if let managed, ready == nil {
                ready = managed
            }
        }

        private func makeLoadTask(priority: TaskPriority) -> Task<ManagedVADContext, Error> {
            Task.detached(priority: priority) {
                guard let path = Bundle.main.url(forResource: "ggml-silero-v5.1.2", withExtension: "bin")?.path else {
                    throw DetectionError.modelUnavailable
                }
                var params = whisper_vad_default_context_params()
                params.n_threads = 1
                params.use_gpu = false
                guard let context = whisper_vad_init_from_file_with_params(path, params) else {
                    throw DetectionError.modelUnavailable
                }
                return ManagedVADContext(context)
            }
        }
    }

    private static let frameSampleCount = 512
    private static let frameByteCount = frameSampleCount * MemoryLayout<Int16>.size
    private static let pendingCompactionThreshold = frameByteCount * 16
    private static let contextPool = ContextPool()

    private let queue = DispatchQueue(label: "com.voiceink.speechGate", qos: .userInitiated)
    private var context: OpaquePointer?
    private let output: (Data) -> Void
    private var pending = Data()
    private var pendingOffset = 0
    private var sampleBuffer = [Float](repeating: 0, count: RecordingSpeechGate.frameSampleCount)
    private var preRoll: [Data] = []
    private var consecutiveSpeechFrames = 0
    private var hangoverFrames = 0
    private var hasSpeech = false
    private var failed = false
    private var closed = false

    static func preload() {
        Task(priority: .utility) {
            await contextPool.preload()
        }
    }

    static func shutdown() async {
        await contextPool.shutdown()
    }

    static func create(output: @escaping (Data) -> Void) async throws -> RecordingSpeechGate {
        let context = try await contextPool.acquire()
        return RecordingSpeechGate(context: context, output: output)
    }

    private init(context: OpaquePointer, output: @escaping (Data) -> Void) {
        self.context = context
        self.output = output
    }

    deinit { releaseContext() }

    private func releaseContext() {
        guard let context else { return }
        self.context = nil
        whisper_vad_free(context)
    }

    func receive(_ data: Data) {
        queue.async { [self] in
            guard !closed, !failed else { return }
            pending.append(data)
            // Silero uses 512 samples (32 ms) per inference window.
            while pending.count - pendingOffset >= Self.frameByteCount {
                let start = pending.startIndex + pendingOffset
                let end = start + Self.frameByteCount
                let frame = pending.subdata(in: start..<end)
                pendingOffset += Self.frameByteCount
                process(frame)
            }
            compactPendingIfNeeded()
        }
    }

    /// Called after the recorder has drained its audio queue. Does not wait for the network.
    func finish() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let remaining = pending.count - pendingOffset
                if !closed, remaining > 0 {
                    let start = pending.startIndex + pendingOffset
                    var frame = Data(capacity: Self.frameByteCount)
                    frame.append(pending.subdata(in: start..<pending.endIndex))
                    if remaining < Self.frameByteCount {
                        frame.append(Data(count: Self.frameByteCount - remaining))
                    }
                    process(frame)
                }
                closed = true
                pending.removeAll()
                pendingOffset = 0
                preRoll.removeAll()
                // Free the C VAD context on `queue` before resuming so `deinit` cannot race with process teardown.
                releaseContext()
                if failed {
                    continuation.resume(throwing: DetectionError.inferenceFailed)
                } else {
                    continuation.resume(returning: hasSpeech)
                }
            }
        }
    }

    func cancel() {
        queue.async { [self] in
            closed = true
            pending.removeAll()
            pendingOffset = 0
            preRoll.removeAll()
            releaseContext()
        }
    }

    private func compactPendingIfNeeded() {
        // Amortize buffer compaction instead of shifting `pending` on every 32 ms frame.
        if pendingOffset == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingOffset = 0
        } else if pendingOffset >= Self.pendingCompactionThreshold {
            let start = pending.startIndex
            pending.removeSubrange(start..<(start + pendingOffset))
            pendingOffset = 0
        }
    }

    private func process(_ frame: Data) {
        guard !failed, let context else { return }
        let sampleCount = frame.count / 2
        if sampleBuffer.count != sampleCount {
            sampleBuffer = [Float](repeating: 0, count: sampleCount)
        }
        frame.withUnsafeBytes { rawBytes in
            let bytes = rawBytes.bindMemory(to: UInt8.self)
            for index in 0..<sampleCount {
                let byteIndex = index * 2
                let sample = Int16(bitPattern: UInt16(bytes[byteIndex]) | UInt16(bytes[byteIndex + 1]) << 8)
                sampleBuffer[index] = Float(sample) / 32_768
            }
        }
        guard whisper_vad_detect_speech_no_reset(context, sampleBuffer, Int32(sampleCount)),
            whisper_vad_n_probs(context) == 1,
            let probabilities = whisper_vad_probs(context), probabilities[0].isFinite
        else {
            failed = true
            return
        }

        let isSpeech = probabilities[0] >= 0.5
        consecutiveSpeechFrames = isSpeech ? consecutiveSpeechFrames + 1 : 0
        if consecutiveSpeechFrames >= 2 {
            hasSpeech = true
            hangoverFrames = 10
        }

        if hangoverFrames > 0 {
            for buffered in preRoll { output(buffered) }
            preRoll.removeAll(keepingCapacity: true)
            output(frame)
            hangoverFrames -= 1
        } else {
            // Keep 320 ms locally to preserve word beginnings; never send silence alone.
            preRoll.append(frame)
            if preRoll.count > 10 { preRoll.removeFirst() }
        }
    }
}
