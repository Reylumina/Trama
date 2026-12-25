import CoreModelKit
import SwiftUI
import UIKit

/// 纸感主题色板（纯不可变值类型，三套色板预构建为静态常量，零运行时闭包分配）：
/// - 燕麦暖纸（暖米 + 珊瑚朱砂）
/// - 晨雾瓷白（冷瓷蓝白 + 普鲁士蓝）
/// - 松烟青纸（淡竹青 + 松石墨绿）
/// 深色模式分别对应三套低眩光环境暗展墙，全部强调色与纯白前景满足 WCAG AA >= 4.5:1 对比度。
struct EditorialPalette: Equatable, Sendable {
    let theme: LightPaperTheme
    let pageLight: UInt32
    let pageDark: UInt32
    let cardLight: UInt32
    let cardDark: UInt32
    let bubbleLight: UInt32
    let bubbleDark: UInt32
    let inkLight: UInt32
    let inkDark: UInt32
    let accentLight: UInt32
    let accentDark: UInt32

    let pageUIColor: UIColor
    let cardUIColor: UIColor
    let bubbleUIColor: UIColor
    let inkUIColor: UIColor
    let accentUIColor: UIColor

    var page: Color { Color(uiColor: pageUIColor) }
    var card: Color { Color(uiColor: cardUIColor) }
    var bubble: Color { Color(uiColor: bubbleUIColor) }
    var ink: Color { Color(uiColor: inkUIColor) }
    var accent: Color { Color(uiColor: accentUIColor) }
    /// 强调色淡底：选中胶囊、圆钮、图标印章、高亮行的底色。
    var accentSoft: Color { accent.opacity(Theme.tintedFillOpacity) }

    private init(
        theme: LightPaperTheme,
        pageLight: UInt32,
        pageDark: UInt32,
        cardLight: UInt32,
        cardDark: UInt32,
        bubbleLight: UInt32,
        bubbleDark: UInt32,
        inkLight: UInt32,
        inkDark: UInt32,
        accentLight: UInt32,
        accentDark: UInt32
    ) {
        self.theme = theme
        self.pageLight = pageLight
        self.pageDark = pageDark
        self.cardLight = cardLight
        self.cardDark = cardDark
        self.bubbleLight = bubbleLight
        self.bubbleDark = bubbleDark
        self.inkLight = inkLight
        self.inkDark = inkDark
        self.accentLight = accentLight
        self.accentDark = accentDark
        self.pageUIColor = Self.dynamic(light: pageLight, dark: pageDark)
        self.cardUIColor = Self.dynamic(light: cardLight, dark: cardDark)
        self.bubbleUIColor = Self.dynamic(light: bubbleLight, dark: bubbleDark)
        self.inkUIColor = Self.dynamic(light: inkLight, dark: inkDark)
        self.accentUIColor = Self.dynamic(light: accentLight, dark: accentDark)
    }

    /// 燕麦暖纸（默认）：温润米白纸底 + 清雅暖石气泡 + 朱砂红；深色为暖墨展墙。
    static let oatPaper = EditorialPalette(
        theme: .oatPaper,
        pageLight: 0xF7F4EE,
        pageDark: 0x161412,
        cardLight: 0xFDFCF9,
        cardDark: 0x201D1A,
        bubbleLight: 0xEFECE5,
        bubbleDark: 0x2A2622,
        inkLight: 0x1C1917,
        inkDark: 0xEDE9E2,
        accentLight: 0xB84A32,
        accentDark: 0xC24D35
    )

    /// 晨雾瓷白：清冽冷瓷蓝白底 + 银雾气泡 + 普鲁士蓝；深色为冷夜石板。
    static let porcelain = EditorialPalette(
        theme: .porcelain,
        pageLight: 0xF4F7FA,
        pageDark: 0x11151B,
        cardLight: 0xFFFFFF,
        cardDark: 0x1A2029,
        bubbleLight: 0xEBEEF2,
        bubbleDark: 0x232A35,
        inkLight: 0x141920,
        inkDark: 0xEBF0F6,
        accentLight: 0x1E568E,
        accentDark: 0x3572B0
    )

    /// 松烟青纸：护眼淡竹青纸底 + 雾青气泡 + 松石墨绿；深色为暗松烟墙。
    static let ochreGazette = EditorialPalette(
        theme: .ochreGazette,
        pageLight: 0xEFF3EE,
        pageDark: 0x111714,
        cardLight: 0xF9FBF8,
        cardDark: 0x1A221D,
        bubbleLight: 0xE4EAE3,
        bubbleDark: 0x232D27,
        inkLight: 0x17201A,
        inkDark: 0xE8EFE9,
        accentLight: 0x26664B,
        accentDark: 0x2F7D5C
    )

    static func palette(for theme: LightPaperTheme) -> EditorialPalette {
        switch theme {
        case .oatPaper: return .oatPaper
        case .porcelain: return .porcelain
        case .ochreGazette: return .ochreGazette
        }
    }

    static func == (lhs: EditorialPalette, rhs: EditorialPalette) -> Bool {
        lhs.theme == rhs.theme
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            UIColor(identityHex: traits.userInterfaceStyle == .dark ? dark : light)
        }
    }
}

private struct EditorialPaletteKey: EnvironmentKey {
    static let defaultValue: EditorialPalette = .oatPaper
}

extension EnvironmentValues {
    var editorialPalette: EditorialPalette {
        get { self[EditorialPaletteKey.self] }
        set { self[EditorialPaletteKey.self] = newValue }
    }
}
