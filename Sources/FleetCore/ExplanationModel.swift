import Foundation
import Observation

/// The picker, request arguments and answer attribution all use the same selection.
public struct ExplanationModel: Identifiable, Hashable, Sendable {
    public enum Effort: String, CaseIterable, Sendable {
        case low, medium, high, xhigh
        public var name: String { self == .xhigh ? "Extra High" : rawValue.capitalized }
    }

    public let agent: TaskAgent
    public let id: String
    public let name: String
    public let efforts: [Effort]

    fileprivate init(_ agent: TaskAgent, _ id: String, _ name: String, extraHigh: Bool = false) {
        self.agent = agent
        self.id = id
        self.name = name
        efforts = extraHigh ? Effort.allCases : [.low, .medium, .high]
    }
}

extension TaskAgent {
    /// Offer lightweight defaults first. Never accept an arbitrary model or flag from preferences.
    public var models: [ExplanationModel] {
        switch self {
        case .antigravity:
            [
                .init(self, "gemini-4-neon", "Gemini 4 Neon", extraHigh: true),
                .init(self, "gemini-4-carbon", "Gemini 4 Carbon"),
                .init(self, "gemini-4-hydrogen", "Gemini 4 Hydrogen", extraHigh: true),
                .init(self, "claude-sonnet-5-5", "Claude Sonnet 5.5"),
                .init(self, "claude-opus-5-5", "Claude Opus 5.5")
            ]
        case .claude:
            [
                .init(self, "claude-haiku-5-5", "Claude Haiku 5.5"),
                .init(self, "claude-sonnet-5-5", "Claude Sonnet 5.5"),
                .init(self, "claude-opus-5-5", "Claude Opus 5.5")
            ]
        case .codex:
            [
                .init(self, "gpt-6-luna", "GPT-6 Luna", extraHigh: true),
                .init(self, "gpt-6-sol", "GPT-6 Sol", extraHigh: true),
                .init(self, "gpt-6-astra", "GPT-6 Astra", extraHigh: true),
                .init(self, "gpt-6.1-sol", "GPT-6.1 Sol", extraHigh: true),
                .init(self, "gpt-6.1-terra", "GPT-6.1 Terra", extraHigh: true),
                .init(self, "gpt-6.2-sol", "GPT-6.2 Sol", extraHigh: true),
                .init(self, "gpt-6.2-astra", "GPT-6.2 Astra", extraHigh: true),
                .init(self, "gpt-6.3-astra", "GPT-6.3 Astra", extraHigh: true)
            ]
        }
    }

    public var recommended: ExplanationChoice { ExplanationChoice(model: models[0], effort: .low) }

    /// Keep existing defaults stable, even as measured latency recommendations change.
    public var speedSuggestion: ExplanationChoice {
        let id = switch self {
        case .claude: "claude-sonnet-5-5"
        case .codex: "gpt-6.1-terra"
        case .antigravity: "gemini-4-carbon"
        }
        return ExplanationChoice(model: models.first { $0.id == id } ?? recommended.model, effort: .low)
    }
}

public struct ExplanationChoice: Hashable, Sendable {
    public let model: ExplanationModel
    public let effort: ExplanationModel.Effort
    public var agent: TaskAgent { model.agent }
    public var title: String { "\(model.name) · \(effort.name)" }
    public var source: String { "\(agent.name) · \(title)" }
    public var modelArgument: String {
        agent == .antigravity ? "\(model.id)-\(effort.rawValue)" : model.id
    }

    public init(model: ExplanationModel, effort: ExplanationModel.Effort) {
        self.model = model
        self.effort = model.efforts.contains(effort) ? effort : .low
    }
}

@MainActor @Observable
public final class ExplanationPreferences {
    private static let agentKey = "activityExplanationAgent"
    private let defaults: UserDefaults
    private var choices = [TaskAgent: ExplanationChoice]()
    public private(set) var activeAgent: TaskAgent?
    public var active: ExplanationChoice? { activeAgent.map { choice(for: $0) } }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let provider = defaults.string(forKey: Self.agentKey)
        activeAgent = provider.flatMap(TaskAgent.init(rawValue:))
        // A removed preview provider must never opt a user into a cloud service.
        if provider == "apple" { defaults.removeObject(forKey: Self.agentKey) }
        for agent in TaskAgent.allCases {
            guard let saved = defaults.dictionary(forKey: Self.key(agent)) as? [String: String] else { continue }
            guard let model = agent.models.first(where: { $0.id == saved["model"] }),
                  let effort = ExplanationModel.Effort(rawValue: saved["effort"] ?? ""),
                  model.efforts.contains(effort) else {
                // Don't silently send a request to a different model after an update.
                if activeAgent == agent { activeAgent = nil }
                continue
            }
            choices[agent] = ExplanationChoice(model: model, effort: effort)
        }
    }

    private static func key(_ agent: TaskAgent) -> String { "activityModel.\(agent.rawValue)" }

    public func choice(for agent: TaskAgent) -> ExplanationChoice {
        choices[agent] ?? agent.recommended
    }

    public func select(_ choice: ExplanationChoice) {
        choices[choice.agent] = choice
        defaults.set(["model": choice.model.id, "effort": choice.effort.rawValue], forKey: Self.key(choice.agent))
    }

    public func enable(_ agent: TaskAgent?) {
        if let agent { select(choice(for: agent)) }
        activeAgent = agent
        defaults.set(agent?.rawValue, forKey: Self.agentKey)
    }
}
