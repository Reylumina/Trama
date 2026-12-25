import Foundation

/// 模型目录。
///
/// 模型名称为空时禁止随意推断或沿用过期名称：占位与默认值均统一采用
/// **截至 2026-11-14 当天各服务商在售的最新模型**。
///
/// 截至 2026-11-14 的依据：
/// - DeepSeek：`deepseek-chat` / `deepseek-reasoner` 已于 2026-07-24 弃用，现行模型名
///   `deepseek-flash`（指向 DeepSeek-V4.1-Flash-1017），上下文 1M，最大输出 384K；
/// - OpenRouter：使用最新快照 `deepseek/deepseek-v4.1-flash-1017`；
/// - Anthropic：使用最新 Opus 5.5 系列 `claude-opus-5-5`（上下文 1M）。
///
/// 此列表仅用于**占位与缺省回退**。实际发送请求时，优先使用用户配置；
/// 用户未配置时采用该默认值，确保未指定模型时流程仍可正常执行。
enum ModelCatalog {

    /// 各家截至 2026-11-14 的最新模型。
    static func latest(for kind: ProviderKind) -> String? {
        switch kind {
        case .deepseek:
            return "deepseek-flash"
        case .openRouter:
            // 实测 `GET https://openrouter.ai/api/v1/models`：
            // `deepseek/deepseek-v4.1-flash-1017`（created 1792225624，2026-10-17）
            // 比滚动别名 `deepseek/deepseek-v4.1-flash` 更新，取快照版。
            return "deepseek/deepseek-v4.1-flash-1017"
        case .anthropic:
            return "claude-opus-5-5"
        case .gemini:
            return "gemini-4-carbon"
        case .openAICompatible:
            return nil
        }
    }

    /// 上下文窗口。在役 Claude、Gemini、DeepSeek 与 gpt-6 模型均为 1M。
    static func contextWindow(for model: String) -> Int? {
        let name = model.lowercased()
        if name.contains("deepseek") { return 1_000_000 }
        if name.contains("gpt-6") { return 1_000_000 }
        if name.contains("gemini") { return 1_000_000 }
        if name.contains("claude") { return 1_000_000 }
        return nil
    }
}

