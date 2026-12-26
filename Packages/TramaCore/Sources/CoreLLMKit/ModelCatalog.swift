import CoreModelKit
import Foundation

/// 各服务商缺省模型目录（2026-12-26 基线），仅在用户未指定模型时作为占位与回退。
public enum ModelCatalog {

    /// 各服务商默认模型 ID。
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

