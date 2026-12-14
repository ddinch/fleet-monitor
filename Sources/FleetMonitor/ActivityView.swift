import FleetCore
import SwiftUI

struct ActivityView: View {
    let summary: ActivitySummary
    let answer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let text = answer {
                Text(verbatim: text)
                    .font(.system(size: 13)).foregroundStyle(Color.primary).lineSpacing(2)
            } else {
                Text(verbatim: summary.headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text(verbatim: summary.detail)
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .lineSpacing(1)
            }
            HStack(spacing: 18) {
                meter(.cpu, summary.cpu)
                if let gpu = summary.gpu { meter(.gpu, gpu) }
            }
            .padding(.top, 3)
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(summary.process ?? "Current activity on the selected Mac")
    }

    private func meter(_ metric: Metric, _ value: Double) -> some View {
        HStack(spacing: 7) {
            Text(metric.rawValue)
            GeometryReader { proxy in
                Capsule().fill(Color.primary.opacity(0.09))
                    .overlay(alignment: .leading) {
                        Capsule().fill(metric.color)
                            .frame(width: proxy.size.width * value / 100)
                    }
            }
            .frame(height: 5)
            Text(percent(value)).frame(width: 34, alignment: .trailing)
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(summary.resource == metric ? Color.primary : Color.caption)
        .accessibilityElement(children: .combine)
    }
}
