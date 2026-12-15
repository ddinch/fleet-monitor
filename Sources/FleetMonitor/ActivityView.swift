import FleetCore
import SwiftUI

struct ActivityView: View {
    let summary: ActivitySummary
    let answer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
            if !summary.agents.isEmpty {
                agentsBlock
            }
            if !summary.memoryHolders.isEmpty, answer != nil || summary.resource != .ram {
                memoryBlock
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(summary.process ?? "Current activity on the selected Mac")
    }

    private var agentsBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(summary.agents.prefix(4).enumerated()), id: \.offset) { _, session in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: session.viaSSH ? "network" : "terminal")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(session.isBusy ? Color.accentColor : Color.secondary)
                        .frame(width: 12)
                    Text(verbatim: formatAgent(session))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.primary.opacity(0.86))
                        .lineLimit(2)
                }
            }
        }
        .padding(.top, 2)
    }

    private var memoryBlock: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "memorychip")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.teal)
                .frame(width: 12)
            Text(verbatim: formatMemory(summary.memoryHolders))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.82))
                .lineLimit(2)
        }
        .padding(.top, summary.agents.isEmpty ? 2 : 0)
    }

    private func formatAgent(_ session: ActivitySummary.AgentSession) -> String {
        var parts = [session.name]
        if let project = session.project {
            parts.append(project)
        }
        if let activity = session.activity {
            parts.append(activity)
        }
        var line = parts.joined(separator: " · ")
        if let host = session.host {
            line += " (\(host))"
        }
        return line
    }

    private func formatMemory(_ holders: [ActivitySummary.MemoryHolder]) -> String {
        let items = holders.map { holder in
            if holder.gigabytes >= 0.1 {
                return "\(holder.name) \(String(format: "%.1f", holder.gigabytes)) GB"
            }
            return holder.name
        }
        return "RAM \(summary.ramPercent)% · " + items.joined(separator: " · ")
    }
}
