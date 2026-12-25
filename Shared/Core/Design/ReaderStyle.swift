import Foundation
import SwiftUI

/// 阅读与写作共用的排版与配色换算。
enum ReaderStyle {
    static func page(for palette: EditorialPalette) -> Color {
        palette.page
    }

    static func ink(for palette: EditorialPalette) -> Color {
        palette.ink
    }

    static func bodyFont(size: CGFloat) -> Font {
        Font.system(size: size, weight: .regular)
    }

    /// 将行距倍数转换为额外行间距。
    static func lineSpacing(size: CGFloat, lineHeight: Double) -> CGFloat {
        max(0, size * CGFloat(lineHeight - 1))
    }

    /// 正文栏最大宽度：每行不超过 36 个汉字。
    static func bodyMaxWidth(size: CGFloat) -> CGFloat {
        size * 36
    }

    static func highlightColor(current: Bool, palette: EditorialPalette) -> Color {
        current ? palette.accent.opacity(0.45) : palette.accent.opacity(0.24)
    }
}
