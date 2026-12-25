import SwiftUI

/// 三个一级目的地：灵感、阅读与设置。
enum AppDestination: String, CaseIterable, Identifiable {
    case inspire = "灵感"
    case reader = "阅读"
    case settings = "设置"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .inspire: return "sparkles"
        case .reader: return "book.pages"
        case .settings: return "gearshape"
        }
    }
}
