import Foundation

/// 历史思维链在多轮对话中的回灌策略。
public enum ReasoningContextPolicy: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case none
    case recentTwo
    case all

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "不回灌历史"
        case .recentTwo: return "最近 2 轮"
        case .all: return "全部保留"
        }
    }
}

/// 设置页「外观」里的主题选择（跟随系统 / 浅色 / 深色）。
public enum AppTheme: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 设置页「外观」里的纸感主题。
public enum LightPaperTheme: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case oatPaper
    case porcelain
    case ochreGazette

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .oatPaper: return "燕麦暖纸"
        case .porcelain: return "晨雾瓷白"
        case .ochreGazette: return "松烟青纸"
        }
    }
}
