import Foundation

/// One successful response, in memory only. Keep the original time and meters
/// with its text. Once the meters tick, require a matching process sample.
public struct RecentExplanation: Sendable {
    private let device: Device
    private let source: ExplanationChoice
    private let point: Point?
    public let time: Date
    public let summary: ActivitySummary
    public let answer: String

    public init(device: Device, source: ExplanationChoice, time: Date, summary: ActivitySummary,
                answer: String, point: Point? = nil) {
        self.device = device
        self.source = source
        self.point = point
        self.time = time
        self.summary = summary
        self.answer = answer
    }

    private func sameSource(_ target: Device, _ selection: ExplanationChoice) -> Bool {
        target.canSample && target.platform == .macOS && device.id == target.id &&
        device.address == target.address && device.dns == target.dns && source == selection
    }

    public func isSameReading(_ current: Point, on target: Device, using selection: ExplanationChoice,
                              now: Date = .now) -> Bool {
        point == current && (0..<5).contains(now.timeIntervalSince(current.time)) &&
        (0..<5).contains(now.timeIntervalSince(time)) && sameSource(target, selection)
    }

    public func matches(_ current: ActivitySummary, on target: Device, using selection: ExplanationChoice,
                        now: Date = .now) -> Bool {
        guard (0..<30).contains(now.timeIntervalSince(time)), sameSource(target, selection),
              summary.attribution == current.attribution,
              summary.resource == current.resource, summary.process == current.process,
              summary.agents == current.agents,
              summary.leaderPIDs == current.leaderPIDs else { return false }
        let old = summary.snapshot, new = current.snapshot
        guard old.pressure == new.pressure, old.cpuCoverage == new.cpuCoverage,
              old.activeAgents == new.activeAgents,
              abs(old.memoryUsedPercent - new.memoryUsedPercent) <= 3,
              abs(old.cpuPercent - new.cpuPercent) <= 5, close(old.gpuPercent, new.gpuPercent),
              old.leaders.count == new.leaders.count else { return false }
        return zip(old.leaders, new.leaders).allSatisfy { a, b in
            a.task == b.task && a.includesHelpers == b.includesHelpers &&
            abs(a.cpuCores - b.cpuCores) <= 0.3 &&
            a.footprintProcessCount == b.footprintProcessCount &&
            abs(a.memoryGB - b.memoryGB) <= 0.5 && close(a.gpuTimePercent, b.gpuTimePercent)
        }
    }

    private func close(_ lhs: Int?, _ rhs: Int?) -> Bool {
        guard let lhs, let rhs else { return lhs == rhs }
        return abs(lhs - rhs) <= 5
    }
}
