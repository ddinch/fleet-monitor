import Darwin
import Foundation

private let sharedIOQueue = DispatchQueue(label: "FleetMonitor.IO", qos: .utility)

private func setNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}

private func suppressSigPipe(_ fd: Int32) {
    _ = fcntl(fd, F_SETNOSIGPIPE, 1)
}

/// Terminates a running Process with SIGTERM and escalates to SIGKILL if it does not exit promptly.
private final class ProcessTerminator: @unchecked Sendable {
    private let process: Process
    private var killWorkItem: DispatchWorkItem?
    private var terminated = false
    private var exited = false

    init(process: Process) {
        self.process = process
    }

    func markExited() {
        exited = true
        killWorkItem?.cancel()
        killWorkItem = nil
    }

    func terminate(graceSeconds: TimeInterval = 1.5) {
        guard !exited, !terminated, process.isRunning else { return }
        terminated = true
        process.terminate()
        let item = DispatchWorkItem { [process] in
            if process.isRunning, process.processIdentifier > 0 {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
        killWorkItem = item
        sharedIOQueue.asyncAfter(deadline: .now() + graceSeconds, execute: item)
    }
}

public enum Discovery {
    public enum Problem: String, Error, Sendable {
        case missing = "Install Tailscale to see other devices."
        case offline = "Connect Tailscale to see other devices."
        case failed = "Couldn’t refresh Tailscale devices."

        /// Transient discovery failures retain existing healthy fleet connections,
        /// whereas explicit missing/offline states tear down remote peers.
        public var retainsExistingFleet: Bool {
            self == .failed
        }
    }

    public static let defaultTimeout: TimeInterval = 8
    public static let maxOutputBytes = 4 * 1024 * 1024

    public static func devices() async throws -> [Device] {
        let paths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                     "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile) else {
            throw Problem.missing
        }
        return try await devices(executable: path, environment: ProcessInfo.processInfo.environment)
    }

    static func devices(executable path: String, environment: [String: String]) async throws -> [Device] {
        // Tailscale.app also provides the CLI. Finder and login items may have
        // no terminal environment, including when a wrapper launches the app.
        var environment = environment
        environment["TAILSCALE_BE_CLI"] = "1"
        let data = try await runCommand(path: path, arguments: ["status", "--json"],
                                        timeout: defaultTimeout, maxBytes: maxOutputBytes,
                                        environment: environment)
        guard let status = try? JSONDecoder().decode(Tailnet.self, from: data) else {
            throw Problem.failed
        }
        guard let devices = status.devices else {
            throw Problem.offline
        }
        return devices
    }

    /// Runs a bounded command asynchronously without blocking cooperative threads,
    /// cancelling the timeout work item immediately upon completion or task cancellation.
    static func runCommand(path: String, arguments: [String],
                           timeout: TimeInterval = defaultTimeout,
                           maxBytes: Int = maxOutputBytes,
                           input: Data? = nil, directory: URL? = nil,
                           environment: [String: String]? = nil) async throws -> Data {
        final class State: @unchecked Sendable {
            let process = Process()
            let outputPipe = Pipe()
            var readSource: DispatchSourceRead?
            var deadlineItem: DispatchWorkItem?
            var terminator: ProcessTerminator?
            var buffer = Data()
            var pipeClosed = false
            var processExited = false
            var timedOut = false
            var overflowed = false
            var cancelled = false
            var resumed = false
            var continuation: CheckedContinuation<Data, Error>?

            func finishIfReady() {
                guard !resumed else { return }
                if cancelled {
                    resumed = true
                    cleanup()
                    continuation?.resume(throwing: CancellationError())
                    continuation = nil
                    return
                }
                guard pipeClosed && processExited else { return }
                resumed = true
                cleanup()
                if timedOut || overflowed || process.terminationStatus != 0 {
                    continuation?.resume(throwing: Problem.failed)
                } else {
                    continuation?.resume(returning: buffer)
                }
                continuation = nil
            }

            func cancel() {
                guard !resumed else { return }
                cancelled = true
                deadlineItem?.cancel()
                deadlineItem = nil
                readSource?.cancel()
                readSource = nil
                terminator?.terminate(graceSeconds: 0.5)
                finishIfReady()
            }

            private func cleanup() {
                deadlineItem?.cancel()
                deadlineItem = nil
                readSource?.cancel()
                readSource = nil
            }
        }

        let state = State()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sharedIOQueue.async {
                    // Cancellation may reach this queue before the continuation does.
                    if state.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    state.continuation = continuation
                    let task = state.process
                    task.executableURL = URL(fileURLWithPath: path)
                    task.arguments = arguments
                    task.currentDirectoryURL = directory
                    if let environment { task.environment = environment }
                    task.standardInput = FileHandle.nullDevice
                    task.standardError = FileHandle.nullDevice
                    task.standardOutput = state.outputPipe

                    let readHandle = state.outputPipe.fileHandleForReading
                    let writeHandle = state.outputPipe.fileHandleForWriting
                    let readFD = readHandle.fileDescriptor
                    setNonBlocking(readFD)

                    task.terminationHandler = { [weak state = state] _ in
                        guard let state else { return }
                        sharedIOQueue.async {
                            state.terminator?.markExited()
                            state.processExited = true
                            state.finishIfReady()
                        }
                    }

                    do {
                        // Keep prompts out of argv and process listings. Only a
                        // small, bounded input can be buffered before launch.
                        if let input {
                            guard input.count <= 4096 else { throw Problem.failed }
                            let pipe = Pipe()
                            try pipe.fileHandleForWriting.write(contentsOf: input)
                            try pipe.fileHandleForWriting.close()
                            task.standardInput = pipe
                        }
                        try task.run()
                    } catch {
                        try? writeHandle.close()
                        try? readHandle.close()
                        state.resumed = true
                        continuation.resume(throwing: Problem.failed)
                        state.continuation = nil
                        return
                    }
                    try? writeHandle.close()

                    let terminator = ProcessTerminator(process: task)
                    state.terminator = terminator

                    let deadline = DispatchWorkItem {
                        guard !state.resumed else { return }
                        state.timedOut = true
                        state.readSource?.cancel()
                        state.readSource = nil
                        state.pipeClosed = true
                        terminator.terminate(graceSeconds: 0.5)
                        state.finishIfReady()
                    }
                    state.deadlineItem = deadline
                    sharedIOQueue.asyncAfter(deadline: .now() + timeout, execute: deadline)

                    let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: sharedIOQueue)
                    state.readSource = source
                    var scratch = [UInt8](repeating: 0, count: 16_384)
                    source.setEventHandler {
                        while true {
                            let n = scratch.withUnsafeMutableBytes { ptr in
                                Darwin.read(readFD, ptr.baseAddress, ptr.count)
                            }
                            if n > 0 {
                                if state.buffer.count + n > maxBytes {
                                    state.overflowed = true
                                    source.cancel()
                                    state.readSource = nil
                                    state.pipeClosed = true
                                    terminator.terminate(graceSeconds: 0.5)
                                    state.finishIfReady()
                                    return
                                }
                                state.buffer.append(contentsOf: scratch[..<n])
                            } else if n == 0 {
                                source.cancel()
                                state.readSource = nil
                                state.pipeClosed = true
                                state.finishIfReady()
                                return
                            } else {
                                if errno == EAGAIN || errno == EWOULDBLOCK {
                                    return
                                }
                                if errno == EINTR { continue }
                                source.cancel()
                                state.readSource = nil
                                state.pipeClosed = true
                                state.finishIfReady()
                                return
                            }
                        }
                    }
                    source.setCancelHandler {
                        try? readHandle.close()
                    }
                    source.resume()
                }
            }
        } onCancel: {
            sharedIOQueue.async {
                state.cancel()
            }
        }
    }
}

public enum SampleEvent: Sendable {
    case sample(Reading)
    case stopped(String)
}

public enum Monitoring {
    public static let maxLineBufferBytes = 65_536

    public static func stream(for device: Device) throws -> AsyncStream<SampleEvent> {
        if device.local, let native = LocalSampler.stream() {
            return native
        }
        guard let command = Sampler.command(for: device) else {
            return AsyncStream { $0.finish() }
        }
        return try processStream(
            for: command,
            defaultProblem: device.local ? "Sampler stopped" : "SSH unavailable"
        )
    }

    static func processStream(for command: Sampler.Command,
                              defaultProblem: String,
                              maxBufferBytes: Int = maxLineBufferBytes) throws -> AsyncStream<SampleEvent> {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: command.path)
        task.arguments = command.arguments

        let outputPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = outputPipe

        let stdinPipe: Pipe?
        if command.stdin != nil {
            let pipe = Pipe()
            task.standardInput = pipe
            stdinPipe = pipe
        } else {
            task.standardInput = FileHandle.nullDevice
            stdinPipe = nil
        }

        let readHandle = outputPipe.fileHandleForReading
        let writeHandle = outputPipe.fileHandleForWriting
        let readFD = readHandle.fileDescriptor
        setNonBlocking(readFD)

        do {
            try task.run()
        } catch {
            try? writeHandle.close()
            try? readHandle.close()
            if let stdinPipe {
                try? stdinPipe.fileHandleForReading.close()
                try? stdinPipe.fileHandleForWriting.close()
            }
            throw error
        }
        try? writeHandle.close()

        let terminator = ProcessTerminator(process: task)

        if let stdinData = command.stdin, let stdinPipe {
            try? stdinPipe.fileHandleForReading.close()
            let stdinWrite = stdinPipe.fileHandleForWriting
            let stdinFD = stdinWrite.fileDescriptor
            setNonBlocking(stdinFD)
            suppressSigPipe(stdinFD)
            writeAllNonBlocking(data: stdinData, handle: stdinWrite, queue: sharedIOQueue)
        }

        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { sink in
            final class StreamState: @unchecked Sendable {
                var decoder = StreamDecoder()
                var buffer = Data()
                var problem: String
                var cancelled = false
                var finished = false
                var readSource: DispatchSourceRead?
                let terminator: ProcessTerminator
                let sink: AsyncStream<SampleEvent>.Continuation

                init(problem: String, terminator: ProcessTerminator, sink: AsyncStream<SampleEvent>.Continuation) {
                    self.problem = problem
                    self.terminator = terminator
                    self.sink = sink
                }

                func close(sendStopped: Bool) {
                    guard !finished else { return }
                    finished = true
                    readSource?.cancel()
                    readSource = nil
                    terminator.terminate()
                    if sendStopped && !cancelled {
                        sink.yield(.stopped(problem))
                    }
                    sink.finish()
                }
            }

            let state = StreamState(problem: defaultProblem, terminator: terminator, sink: sink)

            task.terminationHandler = { [weak terminator] _ in
                guard let terminator else { return }
                sharedIOQueue.async {
                    terminator.markExited()
                }
            }

            sink.onTermination = { _ in
                sharedIOQueue.async {
                    state.cancelled = true
                    state.close(sendStopped: false)
                }
            }

            sharedIOQueue.async {
                guard !state.finished else { return }
                let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: sharedIOQueue)
                state.readSource = source
                var scratch = [UInt8](repeating: 0, count: 8192)
                source.setEventHandler {
                    guard !state.finished else { return }
                    while true {
                        let n = scratch.withUnsafeMutableBytes { ptr in
                            Darwin.read(readFD, ptr.baseAddress, ptr.count)
                        }
                        if n > 0 {
                            if state.buffer.count + n > maxBufferBytes {
                                state.problem = "Sampler output limit exceeded"
                                state.close(sendStopped: true)
                                return
                            }
                            state.buffer.append(contentsOf: scratch[..<n])
                            while let newline = state.buffer.firstIndex(of: 10) {
                                let line = String(decoding: state.buffer[..<newline], as: UTF8.self)
                                state.buffer.removeSubrange(...newline)
                                if let reading = state.decoder.decode(line, at: .now) {
                                    sink.yield(.sample(reading))
                                } else {
                                    state.problem = Self.diagnose(line: line, fallback: state.problem)
                                }
                            }
                        } else if n == 0 {
                            if !state.buffer.isEmpty {
                                let trailing = String(decoding: state.buffer, as: UTF8.self)
                                state.buffer.removeAll(keepingCapacity: false)
                                if let reading = state.decoder.decode(trailing, at: .now) {
                                    sink.yield(.sample(reading))
                                } else {
                                    state.problem = Self.diagnose(line: trailing, fallback: state.problem)
                                }
                            }
                            state.close(sendStopped: true)
                            return
                        } else {
                            if errno == EAGAIN || errno == EWOULDBLOCK {
                                return
                            }
                            if errno == EINTR { continue }
                            state.close(sendStopped: true)
                            return
                        }
                    }
                }
                source.setCancelHandler {
                    try? readHandle.close()
                }
                source.resume()
            }
        }
    }

    private static func diagnose(line: String, fallback: String) -> String {
        if line.contains("Permission denied") { return "SSH access denied" }
        if line.contains("Host key verification failed") ||
            line.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
            return "Verify SSH host key"
        }
        if line.contains("Connection refused") { return "SSH disabled" }
        if line.contains("Connection timed out") || line.contains("Operation timed out") {
            return "SSH timed out"
        }
        if line.contains("No route to host") || line.contains("Could not resolve hostname") {
            return "SSH unreachable"
        }
        return fallback
    }

    private static func writeAllNonBlocking(data: Data, handle: FileHandle, queue: DispatchQueue) {
        let fd = handle.fileDescriptor
        let bytes = Array(data)
        final class WriteState: @unchecked Sendable {
            var offset = 0
            var source: DispatchSourceWrite?
        }
        let state = WriteState()
        queue.async {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            state.source = source
            source.setEventHandler {
                while state.offset < bytes.count {
                    let written = bytes.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.write(fd, base.advanced(by: state.offset), bytes.count - state.offset)
                    }
                    if written > 0 {
                        state.offset += written
                    } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        return
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        source.cancel()
                        state.source = nil
                        return
                    }
                }
                source.cancel()
                state.source = nil
            }
            source.setCancelHandler {
                try? handle.close()
            }
            source.resume()
        }
    }
}
