import Foundation

/// 设置页「外观」里的主题选择（跟随系统 / 浅色 / 深色）。
enum AppTheme: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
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

/// 设置页「外观」里的纸感主题。
enum LightPaperTheme: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case oatPaper
    case porcelain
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
