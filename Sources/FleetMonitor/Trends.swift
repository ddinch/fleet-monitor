import FleetCore
import SwiftUI

extension Metric {
    var color: Color {
        switch self {
        case .cpu: .blue
        case .gpu: .purple
        case .ram: .teal
        }
    }
}

enum TimeRange: Int, CaseIterable, Identifiable, Hashable {
    case fiveMinutes = 300, hour = 3600, day = 86400
    var id: Self { self }
    var label: String {
        switch self {
        case .fiveMinutes: "5m"
        case .hour: "1h"
        case .day: "24h"
        }
    }

    var timeBucketSeconds: TimeInterval {
        switch self {
        case .fiveMinutes: 1
        case .hour: 5
        case .day: 15
        }
    }
}

@MainActor
struct ChartSeries {
    let machine: Machine
    let machineID: String
    let historyVersion: UInt64
    let range: TimeRange
    let end: Date
    let start: Date
    let startIndex: Int
    let count: Int

    init(machine: Machine, now: Date, range: TimeRange) {
        self.machine = machine
        self.machineID = machine.id
        self.historyVersion = machine.historyVersion
        self.range = range
        self.end = now
        let cutoff = now.addingTimeInterval(-Double(range.rawValue))
        var foundIndex = 0
        var totalCount = 0
        var firstTime: Date?
        machine.withBuffer { buffer in
            foundIndex = buffer.lowerBound(for: cutoff)
            totalCount = buffer.count
            if foundIndex < buffer.count {
                firstTime = buffer[foundIndex].time
            }
        }
        self.startIndex = foundIndex
        self.count = max(0, totalCount - foundIndex)
        // Expand with the first samples instead of compressing them against the right axis.
        self.start = max(cutoff, min(firstTime ?? cutoff, now.addingTimeInterval(-60)))
    }

    var isEmpty: Bool { count == 0 }

    func hasValues(for metric: Metric) -> Bool {
        if metric != .gpu { return count > 0 }
        return machine.withBuffer { buffer in
            guard startIndex < buffer.count else { return false }
            for i in startIndex..<buffer.count where buffer[i].gpu != nil {
                return true
            }
            return false
        }
    }

    func nearest(to fraction: CGFloat) -> Point? {
        let time = start.addingTimeInterval(end.timeIntervalSince(start) * fraction)
        return machine.withBuffer { buffer in
            buffer.nearest(to: time, within: Trend.gap / 2, startingAt: startIndex)
        }
    }
}

private struct PreparedMetricPlot {
    let metric: Metric
    let strokePath: Path
    let areaPath: Path
    let singleDots: [CGPoint]
    let lastPoint: CGPoint?
}

private struct PreparedPlot {
    let gridMajor: Path
    let gridMinor: Path
    let layers: [PreparedMetricPlot]
}

@MainActor
private final class PlotCache {
    static let shared = PlotCache()

    private struct Key: Hashable {
        let machineID: String
        let historyVersion: UInt64
        let range: TimeRange
        let startBucket: Int64
        let endBucket: Int64
        let widthHalfPt: Int
        let heightHalfPt: Int
        let mini: Metric?
        let focus: Metric?
    }

    private var entries = [Key: PreparedPlot]()
    private var order = [Key]()
    private let maxEntries = 64

    func prepared(for series: ChartSeries, size: CGSize, mini: Metric?, focus: Metric?) -> PreparedPlot {
        let bucket = series.range.timeBucketSeconds
        let key = Key(
            machineID: series.machineID,
            historyVersion: series.historyVersion,
            range: series.range,
            startBucket: Int64((series.start.timeIntervalSinceReferenceDate / bucket).rounded()),
            endBucket: Int64((series.end.timeIntervalSinceReferenceDate / bucket).rounded()),
            widthHalfPt: Int((size.width * 2).rounded()),
            heightHalfPt: Int((size.height * 2).rounded()),
            mini: mini,
            focus: focus
        )
        if let hit = entries[key] {
            return hit
        }

        let built = build(series: series, size: size, mini: mini, focus: focus)
        if entries.count >= maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        entries[key] = built
        order.append(key)
        return built
    }

    private func build(series: ChartSeries, size: CGSize, mini: Metric?, focus: Metric?) -> PreparedPlot {
        let inset: CGFloat = mini == nil ? 3 : 1
        let w = max(0, size.width - 2 * inset)
        let h = max(0, size.height - 2 * inset)
        func y(_ value: Double) -> CGFloat { inset + (100 - value) / 100 * h }

        var gridMajor = Path()
        var gridMinor = Path()
        if mini == nil {
            for level in [0.0, 25, 50, 75, 100] {
                let py = y(level)
                if level == 0 {
                    gridMajor.move(to: CGPoint(x: inset, y: py))
                    gridMajor.addLine(to: CGPoint(x: w + inset, y: py))
                } else {
                    gridMinor.move(to: CGPoint(x: inset, y: py))
                    gridMinor.addLine(to: CGPoint(x: w + inset, y: py))
                }
            }
        }

        let metrics: [Metric] = (mini ?? focus).map { [$0] } ?? [.ram, .gpu, .cpu]
        var layers = [PreparedMetricPlot]()
        layers.reserveCapacity(metrics.count)

        series.machine.withBuffer { buffer in
            let slice = series.startIndex <= buffer.count ? buffer[series.startIndex...] : buffer[buffer.count...]
            for metric in metrics {
                let lines = Trend.lines(slice, metric: metric, start: series.start, end: series.end, width: w)
                var strokePath = Path()
                var areaPath = Path()
                var singleDots = [CGPoint]()
                var lastPoint: CGPoint?

                for vertices in lines {
                    guard let first = vertices.first, let last = vertices.last else { continue }
                    let origin = CGPoint(x: first.x + inset, y: y(first.value))
                    var seg = Path()
                    seg.move(to: origin)
                    for vertex in vertices.dropFirst() {
                        seg.addLine(to: CGPoint(x: inset + vertex.x, y: y(vertex.value)))
                    }
                    strokePath.addPath(seg)

                    var area = seg
                    area.addLine(to: CGPoint(x: last.x + inset, y: h + inset))
                    area.addLine(to: CGPoint(x: origin.x, y: h + inset))
                    area.closeSubpath()
                    areaPath.addPath(area)

                    let endCG = CGPoint(x: last.x + inset, y: y(last.value))
                    if vertices.count == 1 {
                        singleDots.append(endCG)
                    }
                    lastPoint = endCG
                }

                layers.append(PreparedMetricPlot(
                    metric: metric,
                    strokePath: strokePath,
                    areaPath: areaPath,
                    singleDots: singleDots,
                    lastPoint: lastPoint
                ))
            }
        }

        return PreparedPlot(gridMajor: gridMajor, gridMinor: gridMinor, layers: layers)
    }
}

/// Static plot layer with cached paths; decoupled from hover state so cursor movement never redraws paths.
struct Plot: View, Equatable {
    let series: ChartSeries
    var mini: Metric?
    var focus: Metric?

    nonisolated static func == (lhs: Plot, rhs: Plot) -> Bool {
        lhs.series.machineID == rhs.series.machineID &&
        lhs.series.historyVersion == rhs.series.historyVersion &&
        lhs.series.range == rhs.series.range &&
        lhs.series.start == rhs.series.start &&
        lhs.series.end == rhs.series.end &&
        lhs.mini == rhs.mini &&
        lhs.focus == rhs.focus
    }

    var body: some View {
        Canvas { context, size in
            let prepared = PlotCache.shared.prepared(for: series, size: size, mini: mini, focus: focus)
            if mini == nil {
                context.stroke(prepared.gridMajor, with: .color(.primary.opacity(0.20)),
                               style: StrokeStyle(lineWidth: 0.6))
                context.stroke(prepared.gridMinor, with: .color(.primary.opacity(0.13)),
                               style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            }
            for layer in prepared.layers {
                let color = layer.metric.color
                context.fill(layer.areaPath, with: .linearGradient(
                    Gradient(colors: [color.opacity(mini != nil ? 0.40 : 0.17), color.opacity(0.02)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(layer.strokePath, with: .color(color),
                               style: StrokeStyle(lineWidth: mini == nil ? 1.6 : 1.2, lineCap: .round, lineJoin: .round))
                let r: CGFloat = mini == nil ? 2.5 : 1
                for dot in layer.singleDots {
                    context.fill(Path(ellipseIn: CGRect(x: dot.x - r, y: dot.y - r, width: 2 * r, height: 2 * r)),
                                 with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Lightweight overlay for hover cursor and live end-dots, isolated from the underlying cached plot.
private struct CursorOverlay: View {
    let series: ChartSeries
    let focus: Metric?
    let cursor: Point?

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 3
            let w = max(0, size.width - 2 * inset)
            let h = max(0, size.height - 2 * inset)
            func y(_ value: Double) -> CGFloat { inset + (100 - value) / 100 * h }
            let metrics: [Metric] = focus.map { [$0] } ?? [.ram, .gpu, .cpu]

            if let cursor {
                let duration = series.end.timeIntervalSince(series.start)
                guard duration > 0 else { return }
                let x = inset + cursor.time.timeIntervalSince(series.start) / duration * w
                var rule = Path()
                rule.move(to: CGPoint(x: x, y: inset))
                rule.addLine(to: CGPoint(x: x, y: size.height - inset))
                context.stroke(rule, with: .color(.secondary), lineWidth: 0.8)
                for metric in metrics {
                    guard let value = cursor[metric] else { continue }
                    let dot = Path(ellipseIn: CGRect(x: x - 3, y: y(value) - 3, width: 6, height: 6))
                    context.fill(dot, with: .color(metric.color))
                    context.stroke(dot, with: .color(.white), lineWidth: 1)
                }
            } else {
                let prepared = PlotCache.shared.prepared(for: series, size: size, mini: nil, focus: focus)
                let r: CGFloat = 2.5
                for layer in prepared.layers {
                    guard let last = layer.lastPoint else { continue }
                    context.fill(Path(ellipseIn: CGRect(x: last.x - r, y: last.y - r, width: 2 * r, height: 2 * r)),
                                 with: .color(layer.metric.color))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct HistoryChart: View {
    let series: ChartSeries
    let focus: Metric?
    let paused: Bool
    private let unavailable: Metric?

    init(series: ChartSeries, focus: Metric?, paused: Bool) {
        self.series = series
        self.focus = focus
        self.paused = paused
        // Only scan for missing GPU values when the chart changes, never while scrubbing.
        self.unavailable = focus.flatMap { series.hasValues(for: $0) ? nil : $0 }
    }

    @State private var fraction: CGFloat?
    @State private var width: CGFloat = 320

    private var cursor: Point? { fraction.flatMap(series.nearest) }

    var body: some View {
        let sample = cursor
        VStack(spacing: 3) {
            HStack(spacing: 6) {
                Plot(series: series, focus: focus)
                    .equatable()
                    .overlay {
                        CursorOverlay(series: series, focus: focus, cursor: sample)
                    }
                    .contentShape(Rectangle())
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            fraction = min(1, max(0, (location.x - 3) / max(width - 6, 1)))
                        case .ended:
                            fraction = nil
                        }
                    }
                    .overlay {
                        if series.isEmpty {
                            Text("No samples in this period").foregroundStyle(.secondary).font(.caption)
                        } else if let unavailable {
                            Text("\(unavailable.rawValue) data unavailable").foregroundStyle(.secondary).font(.caption)
                        }
                    }
                VStack(alignment: .trailing, spacing: 0) {
                    Text("100%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("0%")
                }
                .foregroundStyle(Color.caption)
                .font(.system(size: 10).monospacedDigit())
            }
            .frame(height: 92)

            HStack(spacing: 0) {
                if let sample {
                    Text(sample.time, format: .dateTime.hour().minute().second())
                    ForEach(Metric.allCases) { metric in
                        Spacer()
                        Circle().fill(metric.color).frame(width: 6, height: 6).padding(.trailing, 4)
                        Text("\(metric.rawValue) \(percent(sample[metric]))")
                    }
                } else {
                    Text(series.start, format: .dateTime.hour().minute())
                    Spacer()
                    if let focus { Text("\(focus.rawValue) only").foregroundStyle(focus.color) }
                    Spacer()
                    if paused {
                        Text(series.end, format: .dateTime.hour().minute())
                    } else {
                        Text("Now")
                    }
                }
            }
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(sample == nil ? Color.caption : Color.primary)
            .frame(height: 15)
            .padding(.trailing, sample == nil ? 33 : 0)
        }
    }
}

func percent(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded()))%" } ?? "—"
}
