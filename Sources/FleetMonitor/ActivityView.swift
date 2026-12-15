import FleetCore
import SwiftUI

struct ActivityView: View {
    let summary: ActivitySummary
    let answer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let attribution = summary.attribution, answer != nil || !attribution.contains(summary.headline) {
                Text(verbatim: attribution)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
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
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(summary.process ?? "Current activity on the selected Mac")
    }
}
