import Foundation

public enum Discovery {
    public enum Problem: String, Error, Sendable {
        case missing = "Install Tailscale to see other devices."
        case offline = "Connect Tailscale to see other devices."
        case failed = "Couldn’t refresh Tailscale devices."
    }

    public static func devices() async throws -> [Device] {
        try await Task.detached(priority: .utility) {
            let paths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                         "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
            guard let path = paths.first(where: FileManager.default.isExecutableFile) else {
                throw Problem.missing
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: path)
            task.arguments = ["status", "--json"]
            task.standardInput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            let output = Pipe()
            task.standardOutput = output
            try task.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
                if task.isRunning { task.terminate() }
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw Problem.failed }
            let status = try JSONDecoder().decode(Tailnet.self, from: data)
            guard let devices = status.devices else { throw Problem.offline }
            return devices
        }.value
    }
}

public enum SampleEvent: Sendable {
    case sample(Reading)
    case stopped(String)
}

public enum Monitoring {
    public static func stream(for device: Device) throws -> AsyncStream<SampleEvent> {
        guard let command = Sampler.command(for: device) else { return AsyncStream { $0.finish() } }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: command.path)
        task.arguments = command.arguments
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { sink in
            sink.onTermination = { _ in
                if task.isRunning { task.terminate() }
            }
            DispatchQueue.global(qos: .utility).async {
                var decoder = StreamDecoder()
                var buffer = Data()
                var problem = device.local ? "Sampler stopped" : "SSH unavailable"
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    if buffer.count > 65_536 { break }
                    while let newline = buffer.firstIndex(of: 10) {
                        let line = String(decoding: buffer[..<newline], as: UTF8.self)
                        buffer.removeSubrange(...newline)
                        if let reading = decoder.decode(line, at: .now) {
                            sink.yield(.sample(reading))
                        } else if line.contains("Permission denied") {
                            problem = "SSH access denied"
                        } else if line.contains("Host key verification failed") {
                            problem = "Verify SSH host key"
                        } else if line.contains("Connection refused") {
                            problem = "SSH disabled"
                        }
                    }
                }
                sink.yield(.stopped(problem))
                sink.finish()
            }
        }
    }
}
