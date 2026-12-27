import Foundation

/// 模型家族推理方言，统一供 `ModelContextCatalog` 与各线协议编解码器复用。
public enum ModelFamilyDialect: Equatable, Sendable {
    case deepseek
    case kimi
    case glm
    case qwen
    case gemini
    case claude
    case openAIGenerative
    case openAIReasoning
    case minimax
    case unknown

    public init(model: String) {
        let name = model.lowercased()
        if name.contains("deepseek") {
            self = .deepseek
        } else if name.contains("kimi") || name.contains("moonshot") {
            self = .kimi
        } else if name.contains("glm") {
            self = .glm
        } else if name.contains("qwen") {
            self = .qwen
        } else if name.contains("gemini") {
            self = .gemini
        } else if name.contains("claude") {
            self = .claude
        } else if name.contains("gpt-4.1") || name.contains("gpt-5") || name.contains("gpt-6") || name.contains("gpt-4o") || name.contains("gpt-4-turbo") {
            self = .openAIGenerative
        } else if Self.matchesOpenAIReasoning(name) {
            self = .openAIReasoning
        } else if name.contains("minimax") {
            self = .minimax
        } else {
            self = .unknown
        }
    }

    private static var openAIReasoningRegex: Regex<Substring> {
        #/(?:^|[^a-z0-9])o[134](?:$|[^a-z0-9]|-mini|-pro|-preview)/#
    }

    private static func matchesOpenAIReasoning(_ lowerName: String) -> Bool {
        lowerName.contains(openAIReasoningRegex)
    }

    public var supportsReasoningContent: Bool {
        switch self {
        case .deepseek, .kimi, .glm:
            return true
        default:
            return false
        }
    }
}

/// 模型上下文窗口本地兜底表（仅在上游 `/models` 未下发上下文长度时使用）。
public enum ModelContextCatalog {
    /// 未知模型的默认上下文窗口（token）。
    public static let defaultContextWindow = 128_000

    /// 按常见模型家族提供保守兜底上下文窗口（token）；未命中返回 nil。
    public static func knownContextWindow(for model: String) -> Int? {
        let name = model.lowercased()
        switch ModelFamilyDialect(model: model) {
        case .gemini:
            return 1_000_000
        case .claude:
            return 200_000
        case .openAIGenerative:
            if name.contains("gpt-4.1") || name.contains("gpt-5") || name.contains("gpt-6") {
                return 400_000
            }
            return 128_000
        case .openAIReasoning, .deepseek, .glm, .qwen, .kimi, .minimax:
            return 128_000
        case .unknown:
            return nil
        }
    }

    /// 本地兜底上下文窗口；未知模型默认 128K。
    public static func contextWindow(for model: String) -> Int {
        knownContextWindow(for: model) ?? defaultContextWindow
    }
}
