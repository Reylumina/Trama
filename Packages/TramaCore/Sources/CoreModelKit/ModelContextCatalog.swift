import Foundation

/// 模型上下文窗口本地兜底表（仅在上游 `/models` 未下发上下文长度时使用）。
public enum ModelContextCatalog {
    /// 未知模型的默认上下文窗口（token）。
    public static let defaultContextWindow = 128_000

    /// 现役主流模型家族的兜底上下文窗口（token）；未命中返回 nil。
    public static func knownContextWindow(for model: String) -> Int? {
        let name = model.lowercased()
        let millionFamilies = [
            "deepseek", "gpt", "gemini", "claude",
            "qwen", "glm", "kimi", "moonshot", "minimax",
        ]
        if millionFamilies.contains(where: { name.contains($0) }) {
            return 1_000_000
        }
        return nil
    }

    /// 本地兜底上下文窗口；未知模型默认 128K。
    public static func contextWindow(for model: String) -> Int {
        knownContextWindow(for: model) ?? defaultContextWindow
    }
}
