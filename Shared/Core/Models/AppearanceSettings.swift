import Foundation

/// 历史思维链在多轮对话中的回灌策略（对齐 SillyTavern Reasoning Context 机制）。
enum ReasoningContextPolicy: String, Codable, CaseIterable, Identifiable, Hashable {
    /// 不回灌历史轮次思维链，仅保留当前轮思考（最省上下文、防止长历史文风跑偏）。
    case none
    /// 仅回灌最近 2 轮助手回复的思维链（兼顾连续推理与 KV Cache 稳定）。
    case recentTwo
    /// 全部回灌。
    case all

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "不回灌历史"
        case .recentTwo: return "最近 2 轮"
        case .all: return "全部保留"
        }
    }
}

/// 设置页「外观」里的主题选择（跟随系统 / 浅色 / 深色）。
enum AppTheme: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 设置页「外观」里的纸感主题（三套差异化色相：暖米 / 冷瓷 / 青竹，同步联动深色展墙）。
enum LightPaperTheme: String, Codable, CaseIterable, Identifiable {
    /// 燕麦暖纸（默认）：温润燕麦纸底 + 珊瑚朱砂。
    case oatPaper
    /// 晨雾瓷白：清冽冷瓷蓝白底 + 普鲁士蓝。
    case porcelain
    /// 松烟青纸（rawValue 沿用 `ochreGazette` 保持配置向后兼容）：淡竹青纸底 + 松石墨绿。
    case ochreGazette

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .oatPaper: return "燕麦暖纸"
        case .porcelain: return "晨雾瓷白"
        case .ochreGazette: return "松烟青纸"
        }
    }
}
