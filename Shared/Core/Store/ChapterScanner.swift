import Foundation

/// 正文章节标题扫描器。
///
/// 采用「行规范化 → 句式排误 → 分层文法判定」三段结构：
/// 1. 规范化：剥离行首 Markdown 标题符号（`#`）与对称加粗标记（`**...**`）。
/// 2. 排误：排除对白引号起头、含句末句号/分号/逗号或超长的叙事句。
/// 3. 文法判定：按中文章回体、叙事结构段（序/间/番外/IF/终）、英文章节、独立中文序号与显式 Markdown 标题分层匹配。
enum ChapterScanner {

    // MARK: - 原子词法

    private static let cnNum = #"[零〇一二三四五六七八九十百千万两0-9０-９]+"#
    private static let enWord =
        #"(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|"#
        + #"thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|"#
        + #"twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|"#
        + #"first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)"#
    private static let enOrdinal =
        #"(?:\d+|[IVXLCDM]+|"# + enWord + #"(?:[\s\-]+"# + enWord + #"){0,4})"#
    /// 标题副题后缀：允许分隔符引导副题或括号分篇（如「（上）」），禁止出现逗号/句号/分号。
    private static let subtitleTail =
        #"(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?"#

    // MARK: - 分层规则正则（按语义拆分为独立规则，各自控制大小写敏感性）

    /// 规则 1：中文章回与卷章复合体（第一卷 第十二章、卷一·初遇、上卷、第12话、第１章）。
    private static let cnStructuralRegex = try? NSRegularExpression(
        pattern: #"^(?:"#
            + #"第"# + cnNum + #"[卷部篇辑](?:\s+第"# + cnNum + #"[章节回幕集话折])?"# + subtitleTail
            + #"|[上中下前后]卷(?:\s+第"# + cnNum + #"[章节回幕集话折])?"# + subtitleTail
            + #"|卷"# + cnNum + subtitleTail
            + #"|第"# + cnNum + #"[章节回幕集话折]"# + subtitleTail
            + #")$"#
    )

    /// 规则 2：中文命名结构段（开篇 / 间章与番外 / 收束），支持可选序号与副标题。
    private static let cnNamedSectionRegex = try? NSRegularExpression(
        pattern: #"^(?:序章|序幕|序言|前言|楔子|引子|间章|幕间|番外(?:篇)?|外传|特典|终章|尾章|尾声|后记|完结篇)(?:第?"#
            + cnNum + #")?"# + subtitleTail + #"$"#
    )

    /// 规则 3：IF 分支/平行章节（显式大小写/后缀约束，避免误匹配英文普通条件句 `"If he ..."`）。
    private static let ifSectionRegex = try? NSRegularExpression(
        pattern: #"^(?:"#
            + #"[Ii][Ff][章线篇回](?:第?"# + cnNum + #")?"# + subtitleTail
            + #"|IF(?:\s*(?:第?"# + cnNum + #"|"# + enOrdinal + #"))?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?"#
            + #")$"#
    )

    /// 规则 4：英文章节（数字、罗马数字或英文数词，大小写不敏感）。
    private static let enStructuralRegex = try? NSRegularExpression(
        pattern: #"^(?:"#
            + #"(?:Chapter|Part|Act|Book|Volume|Episode|Section)\s+"# + enOrdinal + #"(?:[\s:：\-—]+[^\n]{1,48})?"#
            + #"|(?:Prologue|Epilogue|Interlude|Prelude|Afterword|Finale)(?:[\s:：\-—]+[^\n]{1,48})?"#
            + #")$"#,
        options: [.caseInsensitive]
    )

    /// 规则 5：独立中文序号标题（如「一、破晓」），仅在段前为空行或文首时生效，避免正文列表误判。
    private static let bareCNOrdinalRegex = try? NSRegularExpression(
        pattern: #"^[零〇一二三四五六七八九十百]+[、．.]\s*[^\n，,。；;]{1,40}$"#
    )

    private struct HeadingRule {
        let regex: NSRegularExpression?
        let requiresBlankBefore: Bool
    }

    private static let headingRules: [HeadingRule] = [
        HeadingRule(regex: cnStructuralRegex, requiresBlankBefore: false),
        HeadingRule(regex: cnNamedSectionRegex, requiresBlankBefore: false),
        HeadingRule(regex: ifSectionRegex, requiresBlankBefore: false),
        HeadingRule(regex: enStructuralRegex, requiresBlankBefore: false),
        HeadingRule(regex: bareCNOrdinalRegex, requiresBlankBefore: true),
    ]

    private static let leadingQuotes = CharacterSet(charactersIn: "“”\"「」『』‘’'")
    private static let trailingSentenceStops = CharacterSet(charactersIn: "。；;，,")
    private static let internalSentenceStops = CharacterSet(charactersIn: "。；;")

    // MARK: - 扫描入口

    static func scan(_ text: String) -> [Chapter] {
        let ns = text as NSString
        guard ns.length > 0 else { return [] }

        var chapters: [Chapter] = []
        var lineStart = 0
        var prevLineBlank = true

        while lineStart < ns.length {
            let range = ns.lineRange(for: NSRange(location: lineStart, length: 0))
            defer { lineStart = range.location + range.length }
            if range.length == 0 { break }

            let rawLine = ns.substring(with: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawLine.isEmpty else {
                prevLineBlank = true
                continue
            }

            if rawLine.count <= 72 {
                let (normalized, isMarkdownHeading) = normalizeHeadingLine(rawLine)
                if isHeadingCandidate(normalized),
                   matchesAnyRule(
                       normalized,
                       isMarkdownHeading: isMarkdownHeading,
                       precededByBlank: prevLineBlank
                   ) {
                    chapters.append(Chapter(title: normalized, location: range.location))
                }
            }
            prevLineBlank = false
        }
        return chapters
    }

    // MARK: - 规范化与排误

    private static func normalizeHeadingLine(_ line: String) -> (text: String, isMarkdownHeading: Bool) {
        var s = line
        var isMarkdown = false
        if s.hasPrefix("#") {
            let afterHashes = s.drop { $0 == "#" }
            if afterHashes.first == " " || afterHashes.first == "\t" {
                s = afterHashes.trimmingCharacters(in: .whitespaces)
                isMarkdown = true
            }
        }
        if s.hasPrefix("**"), s.hasSuffix("**"), s.count > 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        return (s, isMarkdown)
    }

    private static func isHeadingCandidate(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 60,
              let first = line.unicodeScalars.first,
              let last = line.unicodeScalars.last else {
            return false
        }
        if leadingQuotes.contains(first) || trailingSentenceStops.contains(last) {
            return false
        }
        if line.unicodeScalars.contains(where: { internalSentenceStops.contains($0) }) {
            return false
        }
        return true
    }

    // MARK: - 分层匹配

    private static func matchesAnyRule(
        _ line: String,
        isMarkdownHeading: Bool,
        precededByBlank: Bool
    ) -> Bool {
        if isMarkdownHeading, line.count <= 40, !line.contains("，"), !line.contains(",") {
            return true
        }
        let range = NSRange(location: 0, length: (line as NSString).length)
        return headingRules.contains { rule in
            (!rule.requiresBlankBefore || precededByBlank) && matches(rule.regex, in: line, range: range)
        }
    }

    private static func matches(
        _ regex: NSRegularExpression?,
        in text: String,
        range: NSRange
    ) -> Bool {
        regex?.firstMatch(in: text, options: [], range: range) != nil
    }
}
