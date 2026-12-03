import Foundation

// MARK: - Process result

struct ShellResult {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool = false

    var ok: Bool { status == 0 && !timedOut }

    var combined: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var trimmedMessage: String {
        let text = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return "exit \(status)"
        }
        // Keep the tail: ssh/scp put the interesting bit last.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let tail = lines.suffix(6).joined(separator: "\n")
        return String(tail)
    }
}

// MARK: - Shell

enum Shell {
    /// Single-quote a string for a POSIX shell / remote shell.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Run a process without ever blocking the caller's thread.
    /// Reads stdout/stderr on their own threads so big output cannot deadlock the child.
    static func run(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval? = nil
    ) async -> ShellResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<ShellResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = runSync(
                    executable,
                    arguments,
                    environment: environment,
                    currentDirectory: currentDirectory,
                    stdin: stdin,
                    timeout: timeout
                )
                continuation.resume(returning: result)
            }
        }
    }

    private static func runSync(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]?,
        currentDirectory: URL?,
        stdin: Data?,
        timeout: TimeInterval?
    ) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment {
            var env = ProcessInfo.processInfo.environment
            for (k, v) in environment { env[k] = v }
            process.environment = env
        }
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let inPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        let collector = OutputCollector()

        do {
            try process.run()
        } catch {
            return ShellResult(status: -1, stdout: "", stderr: "could not launch \(executable): \(error.localizedDescription)")
        }

        if let stdin, let inPipe {
            DispatchQueue.global(qos: .utility).async {
                inPipe.fileHandleForWriting.write(stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let group = DispatchGroup()

        for (handle, which) in [(outPipe.fileHandleForReading, 0), (errPipe.fileHandleForReading, 1)] {
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    collector.append(chunk, to: which)
                }
                try? handle.close()
                group.leave()
            }
            // readabilityHandler is not used on purpose: blocking reads on a private
            // thread are simpler and never spin the main run loop.
        }

        var timedOut = false
        if let timeout {
            let deadline = DispatchTime.now() + timeout
            let waiter = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                waiter.signal()
            }
            if waiter.wait(timeout: deadline) == .timedOut {
                timedOut = true
                process.terminate()
                _ = waiter.wait(timeout: .now() + 5)
            }
        } else {
            process.waitUntilExit()
        }

        _ = group.wait(timeout: .now() + 10)

        return ShellResult(
            status: timedOut ? -2 : process.terminationStatus,
            stdout: collector.text(for: 0),
            stderr: collector.text(for: 1),
            timedOut: timedOut
        )
    }
}

/// Thread-safe byte collector for child output.
private final class OutputCollector {
    private let lock = NSLock()
    private var buffers: [Int: Data] = [0: Data(), 1: Data()]

    func append(_ data: Data, to index: Int) {
        lock.lock()
        buffers[index, default: Data()].append(data)
        lock.unlock()
    }

    func text(for index: Int) -> String {
        lock.lock()
        let data = buffers[index] ?? Data()
        lock.unlock()
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }
}
