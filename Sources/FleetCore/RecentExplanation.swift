import Foundation

/// One successful response, in memory only. Keep the original time and meters
/// with its text. A new process sample is required even on a cache hit.
public struct RecentExplanation: Sendable {
    private let device: Device
    private let source: ExplanationChoice
    public let time: Date
    public let summary: ActivitySummary
    public let answer: String

    public init(device: Device, source: ExplanationChoice, time: Date, summary: ActivitySummary, answer: String) {
        self.device = device
        self.source = source
        self.time = time
        self.summary = summary
        self.answer = answer
    }

    public func matches(_ current: ActivitySummary, on target: Device, using selection: ExplanationChoice,
                        now: Date = .now) -> Bool {
        guard (0..<30).contains(now.timeIntervalSince(time)), device.id == target.id,
              device.address == target.address, device.dns == target.dns, source == selection,
              summary.resource == current.resource, summary.process == current.process,
              summary.leaderPIDs == current.leaderPIDs else { return false }
        let old = summary.snapshot, new = current.snapshot
        guard old.pressure == new.pressure, abs(old.memoryUsedPercent - new.memoryUsedPercent) <= 3,
              abs(old.cpuPercent - new.cpuPercent) <= 5, close(old.gpuPercent, new.gpuPercent),
              old.leaders.count == new.leaders.count else { return false }
        return zip(old.leaders, new.leaders).allSatisfy { a, b in
            a.process == b.process && a.scriptWords == b.scriptWords && a.libraries == b.libraries &&
            a.viaSSH == b.viaSSH && a.launcher == b.launcher && abs(a.cpuCores - b.cpuCores) <= 0.3 &&
            abs(a.residentGB - b.residentGB) <= 0.5 && close(a.gpuTimePercent, b.gpuTimePercent)
        }
    }

    private func close(_ lhs: Int?, _ rhs: Int?) -> Bool {
        guard let lhs, let rhs else { return lhs == rhs }
        return abs(lhs - rhs) <= 5
    }
}
