import SwiftUI

/// 五个一级目的地：创作 / 阅读 / 世界 / 宇宙 / 设置。
enum AppDestination: String, CaseIterable, Identifiable {
    case compose = "创作"
    case reader = "阅读"
    case world = "世界"
    case universe = "宇宙"
    case settings = "设置"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .compose: return "square.and.pencil"
        // `book.pages` 是新版书本图标；`book` 的旧字形在 iOS 26 上显得陈旧。
        case .reader: return "book.pages"
        case .world: return "point.3.connected.trianglepath.dotted"
        // 宇宙页汇总跨书共享的预设、世界书与技能；
        // 六边形网格与世界页的连接点图标区分开。
        case .universe: return "circle.hexagongrid"
        case .settings: return "gearshape"
        }
    }
}
