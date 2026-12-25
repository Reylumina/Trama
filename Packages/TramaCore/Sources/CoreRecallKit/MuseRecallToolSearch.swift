import Foundation

extension MuseRecallTools {
    // MARK: - search_manuscript

    struct ExactSearchHit {
        let paragraph: ParagraphChunk
        let chapterTitle: String
        let matchRange: NSRange
    }

    static func executeSearch(
        query: String,
        useRegex: Bool,
        caseSensitive: Bool,
        chapter: Int?,
        expand: Bool,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return ToolResult(output: "检索查询不能为空，请提供 query。")
        }
        guard !index.paragraphs.isEmpty else {
            return ToolResult(output: "续写锚点之前暂无正文段落。")
        }

        let cap = expand ? expandedSearchHits : defaultSearchHits
        let scopedChapter: ChapterChunk?
        if let chapter {
            guard let found = index.chapter(chapter) else {
                return ToolResult(
                    output: "未找到第 \(chapter) 章。当前仅可检索续写锚点之前的第 1–\(index.chapters.count) 章。"
                )
            }
            scopedChapter = found
        } else {
            scopedChapter = nil
        }

        let caseLabel = caseSensitive ? "区分大小写" : "忽略大小写"
        if useRegex {
            return executeRegexSearch(
                pattern: clean,
                caseSensitive: caseSensitive,
                caseLabel: caseLabel,
                scopedChapter: scopedChapter,
                cap: cap,
                delivered: delivered,
                index: index
            )
        }

        let parts = clean.split(whereSeparator: \.isWhitespace).map(String.init)
        let terms = parts.isEmpty ? [clean] : parts
        let modeLabel = terms.count >= 2 ? "多词共现" : "精确字面"

        if let scopedChapter {
            return executeScopedLiteralSearch(
                query: clean,
                terms: terms,
                scopedChapter: scopedChapter,
                modeLabel: modeLabel,
                caseSensitive: caseSensitive,
                caseLabel: caseLabel,
                cap: cap,
                delivered: delivered,
                index: index
            )
        }

        let wholeHits = exactSearchHits(
            in: index.paragraphs,
            terms: terms,
            caseSensitive: caseSensitive,
            index: index
        )
        if !wholeHits.isEmpty {
            return ToolResult(
                output: renderExactSearch(
                    hits: wholeHits,
                    scopeLabel: "全书",
                    modeLabel: modeLabel,
                    caseLabel: caseLabel,
                    cap: cap,
                    delivered: delivered
                )
            )
        }
        return renderLexicalFallback(
            query: clean,
            index: index,
            cap: cap,
            delivered: delivered,
            noticeLines: ["精确字面未命中，已自动降级为词法检索。"]
        )
    }

    private static func executeRegexSearch(
        pattern: String,
        caseSensitive: Bool,
        caseLabel: String,
        scopedChapter: ChapterChunk?,
        cap: Int,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        let regex: NSRegularExpression
        do {
            let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            regex = try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            return ToolResult(
                output: "正则表达式语法错误（\(error.localizedDescription)）：无法解析「\(pattern)」。请检查括号、方括号、量词或转义写法，或设置 regex=false 改用精确字面检索。"
            )
        }

        let scoped = scopedChapter?.paragraphs ?? index.paragraphs
        let hits = regexSearchHits(in: scoped, regex: regex, index: index)
        let scopeLabel = scopedChapter.map {
            "第 \($0.chapterNumber) 章 · \($0.displayTitle)"
        } ?? "全书"
        guard !hits.isEmpty else {
            return ToolResult(
                output: "在\(scopeLabel)（续写锚点之前）未找到「\(pattern)」的正则匹配（\(caseLabel)）。请检查模式，或设置 regex=false 改用精确字面检索。"
            )
        }
        return ToolResult(
            output: renderExactSearch(
                hits: hits,
                scopeLabel: scopeLabel,
                modeLabel: "正则",
                caseLabel: caseLabel,
                cap: cap,
                delivered: delivered
            )
        )
    }

    private static func executeScopedLiteralSearch(
        query: String,
        terms: [String],
        scopedChapter: ChapterChunk,
        modeLabel: String,
        caseSensitive: Bool,
        caseLabel: String,
        cap: Int,
        delivered: Set<Int>,
        index: ManuscriptRecallIndex
    ) -> ToolResult {
        let localHits = exactSearchHits(
            in: scopedChapter.paragraphs,
            terms: terms,
            caseSensitive: caseSensitive,
            index: index
        )
        if !localHits.isEmpty {
            return ToolResult(
                output: renderExactSearch(
                    hits: localHits,
                    scopeLabel: "第 \(scopedChapter.chapterNumber) 章 · \(scopedChapter.displayTitle)",
                    modeLabel: modeLabel,
                    caseLabel: caseLabel,
                    cap: cap,
                    delivered: delivered
                )
            )
        }

        let wholeHits = exactSearchHits(
            in: index.paragraphs,
            terms: terms,
            caseSensitive: caseSensitive,
            index: index
        )
        let expandNotice = "第 \(scopedChapter.chapterNumber) 章精确未命中，已自动扩大至全书检索。"
        if !wholeHits.isEmpty {
            return ToolResult(
                output: renderExactSearch(
                    hits: wholeHits,
                    scopeLabel: "全书",
                    modeLabel: modeLabel,
                    caseLabel: caseLabel,
                    cap: cap,
                    delivered: delivered,
                    notice: expandNotice
                )
            )
        }
        return renderLexicalFallback(
            query: query,
            index: index,
            cap: cap,
            delivered: delivered,
            noticeLines: [expandNotice, "精确字面未命中，已自动降级为词法检索。"]
        )
    }

    private static func exactSearchHits(
        in paragraphs: [ParagraphChunk],
        terms: [String],
        caseSensitive: Bool,
        index: ManuscriptRecallIndex
    ) -> [ExactSearchHit] {
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var hits: [ExactSearchHit] = []
        for paragraph in paragraphs {
            let ns = paragraph.text as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            var earliest: NSRange?
            var allFound = true
            for term in terms {
                let found = ns.range(of: term, options: options, range: fullRange)
                if found.location == NSNotFound {
                    allFound = false
                    break
                }
                if earliest == nil || found.location < (earliest?.location ?? NSNotFound) {
                    earliest = found
                }
            }
            if allFound, let earliest {
                let title = index.chapter(paragraph.chapterNumber)?.displayTitle ?? "正文"
                hits.append(ExactSearchHit(
                    paragraph: paragraph,
                    chapterTitle: title,
                    matchRange: earliest
                ))
            }
        }
        return hits
    }

    private static func regexSearchHits(
        in paragraphs: [ParagraphChunk],
        regex: NSRegularExpression,
        index: ManuscriptRecallIndex
    ) -> [ExactSearchHit] {
        var hits: [ExactSearchHit] = []
        for paragraph in paragraphs {
            let fullRange = NSRange(location: 0, length: (paragraph.text as NSString).length)
            guard let match = regex.firstMatch(
                in: paragraph.text,
                options: [],
                range: fullRange
            ), match.range.location != NSNotFound else { continue }
            let title = index.chapter(paragraph.chapterNumber)?.displayTitle ?? "正文"
            hits.append(ExactSearchHit(
                paragraph: paragraph,
                chapterTitle: title,
                matchRange: match.range
            ))
        }
        return hits
    }

    private static func renderExactSearch(
        hits: [ExactSearchHit],
        scopeLabel: String,
        modeLabel: String,
        caseLabel: String,
        cap: Int,
        delivered: Set<Int>,
        notice: String? = nil
    ) -> String {
        let ordered = hits.sorted {
            $0.paragraph.paragraphNumber < $1.paragraph.paragraphNumber
        }
        let total = ordered.count
        let selected = stratifiedSample(ordered, cap: cap)
        let distribution = chapterDistribution(ordered)

        var lines: [String] = [
            "【精确检索｜模式：\(modeLabel)｜范围：\(scopeLabel)｜\(caseLabel)】",
        ]
        if let notice, !notice.isEmpty {
            lines.append(notice)
        }
        lines.append("总命中：\(total) 段｜按章分布：\(distribution)")
        if total > cap {
            lines.append("命中超过单次上限 \(cap)，已按全书进度分桶抽样显示 \(selected.count) 段。")
        }
        for (offset, hit) in selected.enumerated() {
            let readMark = delivered.contains(hit.paragraph.paragraphNumber) ? " [已读]" : ""
            lines.append(
                "[\(offset + 1)] 第 \(hit.paragraph.chapterNumber) 章 · \(hit.chapterTitle) | [P\(hit.paragraph.paragraphNumber)]\(readMark)"
            )
            lines.append("    " + contextSnippet(in: hit.paragraph.text, matching: hit.matchRange))
        }
        return boundedOutput(lines.joined(separator: "\n"), maxChars: maxOutputCharacters)
    }

    private static func contextSnippet(
        in text: String,
        matching range: NSRange,
        before: Int = 54,
        after: Int = 90
    ) -> String {
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return "" }
        let location = max(0, min(range.location, length))
        let matchLength = max(0, min(range.length, length - location))
        let start = max(0, location - before)
        let end = min(length, location + matchLength + after)
        let core = ns.substring(with: NSRange(location: start, length: max(0, end - start)))
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (start > 0 ? "…" : "") + core + (end < length ? "…" : "")
    }

    private static func renderLexicalFallback(
        query: String,
        index: ManuscriptRecallIndex,
        cap: Int,
        delivered: Set<Int>,
        noticeLines: [String]
    ) -> ToolResult {
        let hits = index.lexicalSearchHits(query: query)
        var lines: [String] = [
            "【词法检索｜BM25F（标题权重 3.0 + 正文权重 1.0）+ 短语匹配｜范围：全书】",
        ]
        lines.append(contentsOf: noticeLines)
        guard !hits.isEmpty else {
            lines.append("未找到相关段落。可换用更短的人名、地名、物件名或原句线索。")
            return ToolResult(
                output: boundedOutput(lines.joined(separator: "\n"), maxChars: maxOutputCharacters)
            )
        }

        let ordered = hits.sorted { $0.paragraphNumber < $1.paragraphNumber }
        let total = ordered.count
        let selected = stratifiedSample(ordered, cap: cap)
        lines.append("总命中：\(total) 段｜按章分布：\(chapterDistribution(ordered))")
        if total > cap {
            lines.append("命中超过单次上限 \(cap)，已按全书进度分桶抽样显示 \(selected.count) 段。")
        }
        for (offset, hit) in selected.enumerated() {
            let readMark = delivered.contains(hit.paragraphNumber) ? " [已读]" : ""
            let score = String(format: "%.2f", hit.score)
            lines.append(
                "[\(offset + 1)] 第 \(hit.chapterNumber) 章 · \(hit.chapterTitle) | [P\(hit.paragraphNumber)]\(readMark)｜分数 \(score)｜原因：\(hit.reason)"
            )
            lines.append("    " + hit.preview)
        }
        return ToolResult(
            output: boundedOutput(lines.joined(separator: "\n"), maxChars: maxOutputCharacters)
        )
    }

    private static func chapterDistribution(_ hits: [ExactSearchHit]) -> String {
        var counts: [Int: Int] = [:]
        for hit in hits {
            counts[hit.paragraph.chapterNumber, default: 0] += 1
        }
        return counts.keys.sorted().map { chapter in
            "第\(chapter)章(\(counts[chapter] ?? 0))"
        }.joined(separator: "｜")
    }

    private static func chapterDistribution(_ hits: [ManuscriptSearchHit]) -> String {
        var counts: [Int: Int] = [:]
        for hit in hits {
            counts[hit.chapterNumber, default: 0] += 1
        }
        return counts.keys.sorted().map { chapter in
            "第\(chapter)章(\(counts[chapter] ?? 0))"
        }.joined(separator: "｜")
    }

    private static func stratifiedSample<T>(_ items: [T], cap: Int) -> [T] {
        guard cap > 0, items.count > cap else { return items }
        return (0..<cap).map { bucket in
            let start = bucket * items.count / cap
            let end = (bucket + 1) * items.count / cap
            let sample: Int
            if cap == 1 {
                sample = items.count / 2
            } else if bucket == 0 {
                sample = start
            } else if bucket == cap - 1 {
                sample = end - 1
            } else {
                sample = (start + end) / 2
            }
            return items[min(items.count - 1, max(0, sample))]
        }
    }
}
