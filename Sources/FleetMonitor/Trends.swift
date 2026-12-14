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

enum TimeRange: Int, CaseIterable, Identifiable {
    case fiveMinutes = 300, hour = 3600, day = 86400
    var id: Self { self }
    var label: String {
        switch self {
        case .fiveMinutes: "5m"
        case .hour: "1h"
        case .day: "24h"
        }
    }
}

struct ChartSeries {
    let end: Date
    let start: Date
    let points: ArraySlice<Point>

    init(_ history: [Point], now: Date, range: TimeRange) {
        end = now
        let cutoff = now.addingTimeInterval(-Double(range.rawValue))
        points = Trend.window(history, since: cutoff)
        // Expand with the first samples instead of compressing them against the right axis.
        start = max(cutoff, min(points.first?.time ?? cutoff, now.addingTimeInterval(-60)))
    }

    func nearest(to fraction: CGFloat) -> Point? {
        let time = start.addingTimeInterval(end.timeIntervalSince(start) * fraction)
        var left = points.startIndex
        var right = points.endIndex
        while left < right {
            let mid = (left + right) / 2
            if points[mid].time < time { left = mid + 1 } else { right = mid }
        }
        let closest = [left-1, left].filter(points.indices.contains).map { points[$0] }.min {
            abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time))
        }
        guard let closest, abs(closest.time.timeIntervalSince(time)) <= Trend.gap / 2 else { return nil }
        return closest
    }
}

struct Plot: View {
    let series: ChartSeries
    var mini: Metric?
    var focus: Metric?
    var cursor: Point?

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = mini == nil ? 3 : 1
            let w = size.width - 2 * inset
            let h = size.height - 2 * inset
            func y(_ value: Double) -> CGFloat { inset + (100 - value) / 100 * h }

            if mini == nil {
                for level in [0.0, 25, 50, 75, 100] {
                    var line = Path()
                    line.move(to: CGPoint(x: inset, y: y(level)))
                    line.addLine(to: CGPoint(x: w + inset, y: y(level)))
                    context.stroke(line, with: .color(.primary.opacity(level == 0 ? 0.20 : 0.13)),
                                   style: StrokeStyle(lineWidth: 0.6, dash: level == 0 ? [] : [3, 3]))
                }
            }
            let metrics: [Metric] = (mini ?? focus).map { [$0] } ?? [.ram, .gpu, .cpu]
            for metric in metrics {
                let color = metric.color
                let lines = Trend.lines(series.points, metric: metric, start: series.start, end: series.end, width: w)
                for vertices in lines {
                    guard let first = vertices.first, let last = vertices.last else { continue }
                    let origin = CGPoint(x: first.x + inset, y: y(first.value))
                    var line = Path()
                    line.move(to: origin)
                    for vertex in vertices.dropFirst() {
                        line.addLine(to: CGPoint(x: inset + vertex.x, y: y(vertex.value)))
                    }
                    var area = line
                    area.addLine(to: CGPoint(x: last.x + inset, y: h + inset))
                    area.addLine(to: CGPoint(x: origin.x, y: h + inset))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(
                        Gradient(colors: [color.opacity(mini != nil ? 0.40 : 0.17), color.opacity(0.02)]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                    ))
                    context.stroke(line, with: .color(color),
                                   style: StrokeStyle(lineWidth: mini == nil ? 1.6 : 1.2, lineCap: .round, lineJoin: .round))
                    if vertices.count == 1 || (last.x == lines.last?.last?.x && cursor == nil && mini == nil) {
                        let r: CGFloat = mini == nil ? 2.5 : 1
                        context.fill(Path(ellipseIn: CGRect(x: last.x + inset - r, y: y(last.value) - r,
                                                           width: 2*r, height: 2*r)), with: .color(color))
                    }
                }
            }
            if let cursor {
                let x = inset + cursor.time.timeIntervalSince(series.start) / series.end.timeIntervalSince(series.start) * w
                var rule = Path()
                rule.move(to: CGPoint(x: x, y: inset))
                rule.addLine(to: CGPoint(x: x, y: size.height-inset))
                context.stroke(rule, with: .color(.secondary), lineWidth: 0.8)
                for metric in metrics {
                    guard let value = cursor[metric] else { continue }
                    let dot = Path(ellipseIn: CGRect(x: x-3, y: y(value)-3, width: 6, height: 6))
                    context.fill(dot, with: .color(metric.color))
                    context.stroke(dot, with: .color(.white), lineWidth: 1)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct HistoryChart: View {
    let series: ChartSeries
    let focus: Metric?
    let paused: Bool
    @State private var fraction: CGFloat?

    private var cursor: Point? { fraction.flatMap(series.nearest) }

    var body: some View {
        let sample = cursor
        VStack(spacing: 3) {
            HStack(spacing: 6) {
                Plot(series: series, focus: focus, cursor: sample)
                    .contentShape(Rectangle())
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            fraction = min(1, max(0, (location.x-3) / max(width-6, 1)))
                        case .ended: fraction = nil
                        }
                    }
                    .overlay {
                        if series.points.isEmpty {
                            Text("No samples in this period").foregroundStyle(.secondary).font(.caption)
                        } else if let focus, !series.points.contains(where: { $0[focus] != nil }) {
                            Text("\(focus.rawValue) data unavailable").foregroundStyle(.secondary).font(.caption)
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

    @State private var width: CGFloat = 320
}

func percent(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded()))%" } ?? "—"
}
