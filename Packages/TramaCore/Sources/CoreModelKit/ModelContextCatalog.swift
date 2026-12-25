import Foundation

/// 模型上下文窗口容量单一事实源。
public enum ModelContextCatalog {
    /// 已知旗舰模型的精确上下文窗口（token）；未命中返回 nil。
    public static func knownContextWindow(for model: String) -> Int? {
        let name = model.lowercased()
        if name.contains("deepseek") { return 1_000_000 }
        if name.contains("gpt-6") { return 1_000_000 }
        if name.contains("gemini") { return 1_000_000 }
        if name.contains("claude") { return 1_000_000 }
        if name.contains("qwen") || name.contains("glm") { return 128_000 }
        return nil
    }

    /// 常见模型上下文窗口，未知模型采用 64K 保守估计。
    public static func contextWindow(for model: String) -> Int {
        knownContextWindow(for: model) ?? 64_000
    }
}
