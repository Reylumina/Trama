import Foundation

/// 正文章节标题扫描器。
///
/// 采用「行规范化 → 句式排误 → 分层文法判定」三段结构：
/// 1. 规范化：剥离行首 Markdown 标题符号（`#`）与对称加粗标记（`**...**`）。
/// 2. 排误：排除对白引号起头、含句末句号/分号/逗号或超长的叙事句。
/// 3. 文法判定：按中文章回体、叙事结构段（序/间/番外/IF/终）、英文章节、独立中文序号与显式 Markdown 标题分层匹配。
public enum ChapterScanner {

    // MARK: - 分层规则正则（编译期字面量，规避 Swift 6.0 下 static let Regex 非 Sendable 限制）

    private static var cnStructuralRegex: Regex<Substring> {
        #/^(?:第[零〇一二三四五六七八九十百千万两0-9０-９]+[卷部篇辑](?:\s+第[零〇一二三四五六七八九十百千万两0-9０-９]+[章节回幕集话折])?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?|[上中下前后]卷(?:\s+第[零〇一二三四五六七八九十百千万两0-9０-９]+[章节回幕集话折])?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?|卷[零〇一二三四五六七八九十百千万两0-9０-９]+(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?|第[零〇一二三四五六七八九十百千万两0-9０-９]+[章节回幕集话折](?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?)$/#
    }

    private static var cnNamedSectionRegex: Regex<Substring> {
        #/^(?:序章|序幕|序言|前言|楔子|引子|间章|幕间|番外(?:篇)?|外传|特典|终章|尾章|尾声|后记|完结篇)(?:第?[零〇一二三四五六七八九十百千万两0-9０-９]+)?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?$/#
    }

    private static var ifSectionRegex: Regex<Substring> {
        #/^(?:[Ii][Ff][章线篇回](?:第?[零〇一二三四五六七八九十百千万两0-9０-９]+)?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?|IF(?:\s*(?:第?[零〇一二三四五六七八九十百千万两0-9０-９]+|\d+|[IVXLCDM]+|(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)(?:[\s\-]+(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)){0,4}))?(?:[\s·•・:：\-—－]+[^\n，,。；;]{1,48}|[（(][^\n，,。；;]{1,20}[）)])?)$/#
    }

    private static var enStructuralRegex: Regex<Substring> {
        #/(?i)^(?:(?:Chapter|Part|Act|Book|Volume|Episode|Section)\s+(?:\d+|[IVXLCDM]+|(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)(?:[\s\-]+(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth)){0,4})(?:[\s:：\-—]+[^\n]{1,48})?|(?:Prologue|Epilogue|Interlude|Prelude|Afterword|Finale)(?:[\s:：\-—]+[^\n]{1,48})?)$/#
    }

    private static var bareCNOrdinalRegex: Regex<Substring> {
        #/^[零〇一二三四五六七八九十百]+[、．.]\s*[^\n，,。；;]{1,40}$/#
    }

    private static let leadingQuotes = CharacterSet(charactersIn: "“”\"「」『』‘’'")
    private static let trailingSentenceStops = CharacterSet(charactersIn: "。；;，,")
    private static let internalSentenceStops = CharacterSet(charactersIn: "。；;")

    // MARK: - 扫描入口

    public static func scan(_ text: String) -> [Chapter] {
        let ns = NSString(string: text)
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
        if line.wholeMatch(of: cnStructuralRegex) != nil { return true }
        if line.wholeMatch(of: cnNamedSectionRegex) != nil { return true }
        if line.wholeMatch(of: ifSectionRegex) != nil { return true }
        if line.wholeMatch(of: enStructuralRegex) != nil { return true }
        if precededByBlank, line.wholeMatch(of: bareCNOrdinalRegex) != nil { return true }
        return false
    }
}
