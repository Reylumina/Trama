import Foundation
import SwiftUI

/// 回复内容的 Markdown 解析。
///
/// 行内格式统一交由系统 `AttributedString(markdown:)` 解析；块级仅识别一到三级标题
/// （`#`/`##`/`###`），其余按正文排版，避免小说中的星号与短横线被解析为列表或分隔线。
enum MarkdownInline {
    static func attributed(_ raw: String) -> AttributedString? {
        // 加粗与斜体均委托系统解析；解析失败则回退至纯文本，防止残留不完整的格式标记。
        guard raw.contains("*") || raw.contains("__") else { return nil }
        // 包含方括号或反引号时保留原始内容：标准行内解析会剥离括号或反引号，
        // 而在小说文本中此类符号多为标点或引用，而非 Markdown 语法结构。
        guard !raw.contains("["), !raw.contains("`") else { return nil }
        return try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }

    /// 整行只有分隔线标记（`---`、`***`、`___`）时返回 true。
    ///
    /// 模型生成时常在段落间插入水平分割线；在小说正文中此类符号多属冗余噪点，渲染时予以忽略。
    static func isDivider(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3 else { return false }
        let markers = Set(trimmed)
        return markers == ["-"] || markers == ["*"] || markers == ["_"]
    }

    /// 行首的标题层级（1…3）。不是标题返回 nil。
    static func headingLevel(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#") else { return nil }
        let level = trimmed.prefix(while: { $0 == "#" }).count
        guard (1...3).contains(level) else { return nil }
        // 需后跟空格方判定为标题；类似 "#标签" 的内容不视为标题。
        let rest = trimmed.dropFirst(level)
        guard rest.hasPrefix(" ") || rest.hasPrefix("　") else { return nil }
        return level
    }

    /// 去掉行首的 `#` 和空格，留下标题文字。
    static func strippingHeadingMarker(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let level = trimmed.prefix(while: { $0 == "#" }).count
        return String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)
    }

    /// 行内样式。
    enum InlineStyle { case normal, bold, italic }

    /// 通过系统行内 Markdown 解析生成带样式的 run，标记本身不显示。
    ///
    /// 流式气泡与完成态气泡共享此解析逻辑，避免两套解析差异导致生成结束切换视图时
    /// 出现格式跳变或标记残留。
    static func runs(_ raw: String) -> [(String, InlineStyle)] {
        guard let attributed = attributed(raw) else { return [(raw, .normal)] }

        var runs: [(String, InlineStyle)] = []
        for run in attributed.runs {
            let text = String(attributed.characters[run.range])
            guard !text.isEmpty else { continue }
            let intent = run.inlinePresentationIntent
            let style: InlineStyle
            if intent?.contains(.stronglyEmphasized) == true {
                style = .bold
            } else if intent?.contains(.emphasized) == true {
                style = .italic
            } else {
                style = .normal
            }
            runs.append((text, style))
        }
        return runs.isEmpty ? [(raw, .normal)] : runs
    }

    static func text(_ raw: String) -> Text {
        if let attributed = attributed(raw) {
            return Text(attributed)
        }
        return Text(raw)
    }
}
