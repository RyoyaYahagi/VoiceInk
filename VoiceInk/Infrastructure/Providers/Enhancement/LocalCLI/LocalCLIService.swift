#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

enum LocalCLITemplate: String, CaseIterable, Identifiable {
    case pi
    case claude
    case codex
    case copilot

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pi: return "Pi"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .copilot: return "Copilot"
        }
    }

    var commandTemplate: String {
        switch self {
        case .pi:
            return "pi -ne -ns -p --no-tools --system-prompt \"$VOICEINK_SYSTEM_PROMPT\" \"$VOICEINK_USER_PROMPT\""
        case .claude:
            return "claude -p --model claude-sonnet-5 --effort low \"$VOICEINK_FULL_PROMPT\""
        case .codex:
            return
                "codex exec -m gpt-5.6-luna -c model_reasoning_effort=low --skip-git-repo-check --ephemeral \"$VOICEINK_FULL_PROMPT\""
        case .copilot:
            return "copilot -p \"$VOICEINK_FULL_PROMPT\" -s --no-ask-user --available-tools=__none__ 2>/dev/null"
        }
    }
}

final class LocalCLIService {
    static let commandTemplateKey = "localCLICommandTemplate"
    static let selectedTemplateKey = "localCLISelectedTemplate"
    static let timeoutSecondsKey = "localCLITimeoutSeconds"
    static let defaultTimeoutSeconds: Double = 45

    var commandTemplate: String {
        didSet {
            UserDefaults.standard.set(commandTemplate, forKey: Self.commandTemplateKey)
        }
    }

    var selectedTemplate: LocalCLITemplate {
        didSet {
            UserDefaults.standard.set(selectedTemplate.rawValue, forKey: Self.selectedTemplateKey)
        }
    }

    var timeoutSeconds: Double {
        didSet {
            let clamped = max(5, timeoutSeconds)
            if clamped != timeoutSeconds {
                timeoutSeconds = clamped
                return
            }
            UserDefaults.standard.set(timeoutSeconds, forKey: Self.timeoutSecondsKey)
        }
    }

    var isConfigured: Bool {
        !commandTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init() {
        let savedTemplateRaw = UserDefaults.standard.string(forKey: Self.selectedTemplateKey) ?? ""
        selectedTemplate = LocalCLITemplate(rawValue: savedTemplateRaw) ?? .pi

        commandTemplate = UserDefaults.standard.string(forKey: Self.commandTemplateKey) ?? ""

        let savedTimeout = UserDefaults.standard.double(forKey: Self.timeoutSecondsKey)
        timeoutSeconds = savedTimeout > 0 ? savedTimeout : Self.defaultTimeoutSeconds
    }

    func loadTemplate(_ template: LocalCLITemplate) {
        selectedTemplate = template
        commandTemplate = template.commandTemplate
    }

    func enhance(systemPrompt: String, userPrompt: String) async throws -> String {
        guard isConfigured else {
            throw LocalCLIError.commandNotConfigured
        }

        let fullPrompt = Self.makeFullPrompt(systemPrompt: systemPrompt, userPrompt: userPrompt)
        return try await executeCommand(
            commandTemplate: commandTemplate,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            fullPrompt: fullPrompt,
            timeout: timeoutSeconds
        )
    }

    static func makeFullPrompt(systemPrompt: String, userPrompt: String) -> String {
        """
        # System Message
        <SYSTEM_MESSAGE>
        \(systemPrompt)
        </SYSTEM_MESSAGE>

        # User Message Payload
        <USER_MESSAGE_PAYLOAD>
        \(userPrompt)
        </USER_MESSAGE_PAYLOAD>
        """
    }

    func executeCommand(
        commandTemplate: String,
        systemPrompt: String,
        userPrompt: String,
        fullPrompt: String,
        timeout: Double,
        killGracePeriod: Double = 2
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-lc", commandTemplate]

                var environment = ProcessInfo.processInfo.environment
                environment["PATH"] = ShellCommandEnvironment.preferredPATH(fallback: environment["PATH"])
                environment["VOICEINK_SYSTEM_PROMPT"] = systemPrompt
                environment["VOICEINK_USER_PROMPT"] = userPrompt
                environment["VOICEINK_FULL_PROMPT"] = fullPrompt
                process.environment = environment

                let usesArgumentPrompt =
                    commandTemplate == LocalCLITemplate.codex.commandTemplate
                    || commandTemplate == LocalCLITemplate.claude.commandTemplate
                let inputPipe = usesArgumentPrompt ? nil : Pipe()
                let outputPipe = Pipe()
                let errorPipe = Pipe()
                process.standardInput = inputPipe ?? FileHandle.nullDevice
                process.standardOutput = outputPipe
                process.standardError = errorPipe

                let semaphore = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in
                    semaphore.signal()
                }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: LocalCLIError.executionFailed(error.localizedDescription))
                    return
                }

                // 64KB 超の出力でパイプが詰まって子プロセスが停止しないよう、終了待ち前に並列ドレインする。
                let drainGroup = DispatchGroup()
                let stdoutBuffer = LocalCLIPipeDataBuffer()
                let stderrBuffer = LocalCLIPipeDataBuffer()
                Self.drain(outputPipe.fileHandleForReading, into: stdoutBuffer, group: drainGroup)
                Self.drain(errorPipe.fileHandleForReading, into: stderrBuffer, group: drainGroup)

                if let inputPipe {
                    DispatchQueue.global(qos: .userInitiated).async {
                        if let inputData = fullPrompt.data(using: .utf8) {
                            // 子プロセスの早期終了に伴う書き込み失敗で呼び出し元を落とさない。
                            try? inputPipe.fileHandleForWriting.write(contentsOf: inputData)
                        }
                        try? inputPipe.fileHandleForWriting.close()
                    }
                }

                let waitResult = semaphore.wait(timeout: .now() + timeout)
                if waitResult == .timedOut {
                    Self.terminate(process, semaphore: semaphore, gracePeriod: killGracePeriod)
                    _ = drainGroup.wait(timeout: .now() + 1)
                    continuation.resume(throwing: LocalCLIError.timeout(seconds: timeout))
                    return
                }

                drainGroup.wait()

                let stdout = Self.cleanOutput(stdoutBuffer.stringValue())
                let stderr = Self.cleanOutput(stderrBuffer.stringValue())

                if process.terminationStatus != 0 {
                    let looksLikeCommandNotFound =
                        process.terminationStatus == 127 || stderr.lowercased().contains("command not found")
                    if looksLikeCommandNotFound {
                        continuation.resume(
                            throwing: LocalCLIError.commandNotFound(stderr.isEmpty ? commandTemplate : stderr))
                    } else {
                        continuation.resume(
                            throwing: LocalCLIError.nonZeroExit(status: Int(process.terminationStatus), stderr: stderr))
                    }
                    return
                }

                guard !stdout.isEmpty else {
                    continuation.resume(throwing: LocalCLIError.emptyOutput)
                    return
                }

                continuation.resume(returning: stdout)
            }
        }
    }

    private static func drain(
        _ handle: FileHandle,
        into buffer: LocalCLIPipeDataBuffer,
        group: DispatchGroup
    ) {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? handle.close()
                group.leave()
            }

            let data = handle.readDataToEndOfFile()
            buffer.append(data)
        }
    }

    private static func terminate(
        _ process: Process,
        semaphore: DispatchSemaphore,
        gracePeriod: Double
    ) {
        guard process.isRunning else { return }

        process.terminate()
        if semaphore.wait(timeout: .now() + gracePeriod) == .success {
            return
        }

        // SIGTERM を無視する子プロセスが残留しないよう SIGKILL で強制終了する。
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
        _ = semaphore.wait(timeout: .now() + 1)
    }

    private static func cleanOutput(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class LocalCLIPipeDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ newData: Data) {
        guard !newData.isEmpty else { return }
        lock.lock()
        data.append(newData)
        lock.unlock()
    }

    func stringValue() -> String {
        lock.lock()
        let value = data
        lock.unlock()
        return String(data: value, encoding: .utf8) ?? ""
    }
}

enum LocalCLIError: Error, LocalizedError {
    case commandNotConfigured
    case commandNotFound(String)
    case timeout(seconds: Double)
    case nonZeroExit(status: Int, stderr: String)
    case emptyOutput
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .commandNotConfigured:
            return String(localized: "Local CLI command is not configured. Load a template or enter a command first.")
        case .commandNotFound(let details):
            return String(
                format: String(
                    localized:
                        "Local CLI command was not found. Use an absolute path or fix your shell PATH. Details: %@"),
                details)
        case .timeout(let seconds):
            return String(format: String(localized: "Local CLI command timed out after %lld seconds."), Int64(seconds))
        case .nonZeroExit(let status, let stderr):
            if stderr.isEmpty {
                return String(format: String(localized: "Local CLI command failed with exit code %lld."), Int64(status))
            }
            return String(
                format: String(localized: "Local CLI command failed with exit code %lld: %@"), Int64(status), stderr)
        case .emptyOutput:
            return String(localized: "Local CLI command returned empty output.")
        case .executionFailed(let message):
            return String(format: String(localized: "Failed to execute Local CLI command: %@"), message)
        }
    }
}
