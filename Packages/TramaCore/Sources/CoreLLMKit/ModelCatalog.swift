import CoreModelKit
import Foundation

/// 模型目录。
///
/// 模型名称为空时禁止随意推断或沿用过期名称：占位与默认值均统一采用
/// **截至 2026-12-26 当天各服务商在售的最新模型**。
///
/// 截至 2026-12-26 的依据：
/// - DeepSeek：`deepseek-flash`（指向 2026-12-14 发布的 DeepSeek-V4.1-Flash-1214），上下文 1M；
/// - OpenRouter：使用最新快照 `deepseek/deepseek-v4.1-flash-1214`；
/// - Anthropic：使用 2026-12 发布的最新 Opus 5.6 `claude-opus-5-6`（上下文 1M，最大输出 128K）；
/// - Gemini：使用旗舰 `gemini-4-neon`（上下文 1M）。
///
/// 此列表仅用于**占位与缺省回退**。实际发送请求时，优先使用用户配置；
/// 用户未配置时采用该默认值，确保未指定模型时流程仍可正常执行。
public enum ModelCatalog {

    /// 各家截至 2026-12-26 的最新模型。
    public static func latest(for kind: ProviderKind) -> String? {
        switch kind {
        case .deepseek:
            return "deepseek-flash"
        case .openRouter:
            return "deepseek/deepseek-v4.1-flash-1214"
        case .anthropic:
            return "claude-opus-5-6"
        case .gemini:
            return "gemini-4-neon"
        case .openAICompatible:
            return nil
        }
    }

}

