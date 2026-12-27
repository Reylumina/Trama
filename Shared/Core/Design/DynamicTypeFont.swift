// 正文与气泡的字号缩放。
//
// 「外观」设置中的字号作为基数（默认 17pt，范围 13–28pt），实际显示尺寸随系统
// Dynamic Type 同步缩放，避免在辅助功能大字号下固定不变。

import SwiftUI
import UIKit

enum DynamicTypeFont {
    /// 按指定 Dynamic Type 档位缩放设置字号基数。
    static func bodySize(_ base: Double, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(
            preferredContentSizeCategory: dynamicTypeSize.contentSizeCategory
        )
        return UIFontMetrics(forTextStyle: .body).scaledValue(
            for: CGFloat(max(1, base)),
            compatibleWith: traits
        )
    }
}

extension DynamicTypeSize {
    /// SwiftUI 的档位和 UIKit 的内容尺寸分类没有公开的双向映射。
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }
}

extension View {
    /// 正文/气泡字号：设置值为基础字号，根据系统 Dynamic Type 缩放。
    func dynamicBodyFont(_ baseSize: Double) -> some View {
        modifier(DynamicBodyFontModifier(baseSize: baseSize))
    }
}

struct DynamicBodyFontModifier: ViewModifier {
    let baseSize: Double

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content.font(.system(size: DynamicTypeFont.bodySize(
            baseSize,
            dynamicTypeSize: dynamicTypeSize
        )))
    }
}
