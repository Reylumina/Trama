import CoreTextKit
import Foundation

extension ManuscriptIndex {

    private enum GrepLimits {
        static let maxLiteralGroups = 4
        static let matchedLineMaxLength = 220
        static let neighborLineTrimThreshold = 90
        static let neighborLineTrimLength = 80
        static let sideContextMinLength = 20
        static let smallBookPageThreshold = 2
        static let smallBookMinPerPageCap = 32
        static let multiPageMaxPerPageCap = 4
    }

    /// 详细正文检索：保留全量命中计数、显式正则错误、实体别名展开、多词共现、时间分桶均衡取样与页段分布统计。
    static func grepManuscriptDetailed(
        pages: [String],
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12,
        aliasGroups: [[String]] = [],
        isExcluded: (GrepMatch) -> Bool = { _ in false }
    ) -> GrepSearchResult {
        let query = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, maxMatches > 0 else {
            return GrepSearchResult(matches: [], totalMatchCount: 0, regexError: nil)
        }

        let compiledRegex: NSRegularExpression?
        if regex {
            do {
                compiledRegex = try NSRegularExpression(pattern: query)
            } catch {
                return GrepSearchResult(
                    matches: [],
                    totalMatchCount: 0,
                    regexError: error.localizedDescription
                )
            }
        } else {
            compiledRegex = nil
        }

        let literalGroups = compiledRegex == nil
            ? buildLiteralGroups(query: query, aliasGroups: aliasGroups)
            : []

        var allCandidates: [GrepMatch] = []
        var pageHitCounts: [Int: Int] = [:]
        var totalMatchCount = 0
        var pageStartUTF16 = 0
        let safeContext = max(0, contextLines)
        let perPageCap = pages.count <= GrepLimits.smallBookPageThreshold
            ? max(maxMatches * 4, GrepLimits.smallBookMinPerPageCap)
            : max(2, min(GrepLimits.multiPageMaxPerPageCap, maxMatches))

        for (pageIdx, rawPage) in pages.enumerated() {
            let rawLength = (rawPage as NSString).length
            defer { pageStartUTF16 += rawLength }
            if let limit = causalLimit, pageStartUTF16 >= limit { break }

            let visiblePage = slicePageByCausalLimit(
                rawPage,
                pageStartUTF16: pageStartUTF16,
                rawLength: rawLength,
                causalLimit: causalLimit
            )
            guard !visiblePage.isEmpty else { continue }

            let pageScan = scanPageForGrep(
                visiblePage,
                pageIndex: pageIdx,
                pageStartUTF16: pageStartUTF16,
                compiledRegex: compiledRegex,
                literalGroups: literalGroups,
                contextLines: safeContext,
                perPageCap: perPageCap,
                isExcluded: isExcluded
            )
            if pageScan.hitCount > 0 {
                totalMatchCount += pageScan.hitCount
                pageHitCounts[pageIdx] = pageScan.hitCount
                allCandidates.append(contentsOf: pageScan.keptMatches)
            }
        }

        let sampledMatches = allCandidates.count <= maxMatches
            ? allCandidates
            : sampleTimeBucketMatches(from: allCandidates, limit: maxMatches)
        let distributionSummary = formatPageDistributionSummary(
            pageHitCounts: pageHitCounts,
            totalPageCount: pages.count
        )

        return GrepSearchResult(
            matches: sampledMatches,
            totalMatchCount: totalMatchCount,
            regexError: nil,
            pageDistributionSummary: distributionSummary
        )
    }

    static func grepManuscript(
        fullManuscript: String,
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12
    ) -> [GrepMatch] {
        grepManuscript(
            pages: [fullManuscript],
            pattern: pattern,
            contextLines: contextLines,
            regex: regex,
            causalLimit: causalLimit,
            maxMatches: maxMatches
        )
    }

    // MARK: - 拍平后的单步辅助函数

    private static func buildLiteralGroups(
        query: String,
        aliasGroups: [[String]]
    ) -> [[String]] {
        var aliasLookup: [String: [String]] = [:]
        for group in aliasGroups {
            let cleaned = group
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard cleaned.count >= 2 else { continue }
            for term in cleaned {
                let key = term.lowercased()
                let existing = aliasLookup[key] ?? []
                aliasLookup[key] = mergeCaseInsensitiveTerms(existing, adding: cleaned)
            }
        }
        let rawTokens = query
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let queryTerms = rawTokens.count > 1
            ? Array(rawTokens.prefix(GrepLimits.maxLiteralGroups))
            : [query]
        return queryTerms.map { term in
            if let expanded = aliasLookup[term.lowercased()], !expanded.isEmpty {
                return expanded
            }
            return [term]
        }
    }

    private static func mergeCaseInsensitiveTerms(_ existing: [String], adding items: [String]) -> [String] {
        var out = existing
        var seen = Set(existing.map { $0.lowercased() })
        for item in items where seen.insert(item.lowercased()).inserted {
            out.append(item)
        }
        return out
    }

    private static func slicePageByCausalLimit(
        _ rawPage: String,
        pageStartUTF16: Int,
        rawLength: Int,
        causalLimit: Int?
    ) -> String {
        guard let limit = causalLimit, pageStartUTF16 + rawLength > limit else {
            return rawPage
        }
        let rawNS = rawPage as NSString
        return UTF16Boundary.safePrefix(rawNS, upTo: limit - pageStartUTF16).text
    }

    private static func scanPageForGrep(
        _ visiblePage: String,
        pageIndex: Int,
        pageStartUTF16: Int,
        compiledRegex: NSRegularExpression?,
        literalGroups: [[String]],
        contextLines: Int,
        perPageCap: Int,
        isExcluded: (GrepMatch) -> Bool
    ) -> (keptMatches: [GrepMatch], hitCount: Int) {
        let lines = splitLinesWithUTF16Offsets(visiblePage)
        var pageKeptHead: [GrepMatch] = []
        var pageKeptLast: GrepMatch?
        var hitCount = 0

        for (lineArrayIdx, lineInfo) in lines.enumerated() {
            let matchRange = firstMatchRange(
                in: lineInfo.text,
                compiledRegex: compiledRegex,
                literalGroups: literalGroups
            )
            guard matchRange.location != NSNotFound else { continue }
            let match = buildGrepMatch(
                lines: lines,
                lineIndex: lineArrayIdx,
                matchRange: matchRange,
                pageIndex: pageIndex,
                pageStartUTF16: pageStartUTF16,
                contextLines: contextLines
            )
            guard !isExcluded(match) else { continue }
            hitCount += 1
            if pageKeptHead.count < perPageCap {
                pageKeptHead.append(match)
            } else {
                pageKeptLast = match
            }
        }

        if let last = pageKeptLast {
            pageKeptHead.append(last)
        }
        return (pageKeptHead, hitCount)
    }

    private static func firstMatchRange(
        in line: String,
        compiledRegex: NSRegularExpression?,
        literalGroups: [[String]]
    ) -> NSRange {
        let nsLine = line as NSString
        if let compiledRegex {
            return compiledRegex.firstMatch(
                in: line,
                range: NSRange(location: 0, length: nsLine.length)
            )?.range ?? NSRange(location: NSNotFound, length: 0)
        }

        var earliestMatch = NSRange(location: NSNotFound, length: 0)
        for group in literalGroups {
            guard let groupMatch = firstLiteralHit(in: nsLine, candidates: group) else {
                return NSRange(location: NSNotFound, length: 0)
            }
            if earliestMatch.location == NSNotFound || groupMatch.location < earliestMatch.location {
                earliestMatch = groupMatch
            }
        }
        return earliestMatch
    }

    private static func firstLiteralHit(in nsLine: NSString, candidates: [String]) -> NSRange? {
        for candidate in candidates {
            let found = nsLine.range(of: candidate, options: [.caseInsensitive])
            if found.location != NSNotFound { return found }
        }
        return nil
    }

    private static func buildGrepMatch(
        lines: [(text: String, utf16Start: Int)],
        lineIndex: Int,
        matchRange: NSRange,
        pageIndex: Int,
        pageStartUTF16: Int,
        contextLines: Int
    ) -> GrepMatch {
        let lineInfo = lines[lineIndex]
        let nsLine = lineInfo.text as NSString
        let matchedText = nsLine.substring(with: matchRange)
        let ctxStart = max(0, lineIndex - contextLines)
        let ctxEnd = min(lines.count - 1, lineIndex + contextLines)
        let renderedLines = (ctxStart...ctxEnd).map { idx -> String in
            let lineText = lines[idx].text
            if idx == lineIndex {
                return clippedLineAroundMatch(
                    lineText,
                    matchRange: matchRange,
                    maxLength: GrepLimits.matchedLineMaxLength
                )
            }
            if lineText.count > GrepLimits.neighborLineTrimThreshold {
                return idx < lineIndex
                    ? "…" + String(lineText.suffix(GrepLimits.neighborLineTrimLength))
                    : String(lineText.prefix(GrepLimits.neighborLineTrimLength)) + "…"
            }
            return lineText
        }
        return GrepMatch(
            pageIndex: pageIndex,
            lineNumber: lineIndex + 1,
            utf16Start: pageStartUTF16 + lineInfo.utf16Start + matchRange.location,
            utf16Length: matchRange.length,
            matchedText: matchedText,
            contextSnippet: renderedLines.joined(separator: "\n")
        )
    }

    /// 按文本位置将候选命中均分为多个时间桶并轮询抽样，确保早、中、后期均保留代表性结果。
    private static func sampleTimeBucketMatches(
        from candidates: [GrepMatch],
        limit: Int
    ) -> [GrepMatch] {
        guard candidates.count > limit, limit > 0 else { return Array(candidates.prefix(limit)) }
        guard let minOffset = candidates.first?.utf16Start,
              let maxOffset = candidates.last?.utf16Start,
              maxOffset > minOffset else {
            return Array(candidates.prefix(limit))
        }

        let bucketCount = min(limit, max(3, min(5, limit)))
        let span = Double(maxOffset - minOffset + 1)
        var buckets: [[GrepMatch]] = Array(repeating: [], count: bucketCount)
        for item in candidates {
            let ratio = Double(item.utf16Start - minOffset) / span
            let idx = min(bucketCount - 1, max(0, Int(ratio * Double(bucketCount))))
            buckets[idx].append(item)
        }

        var picked: [GrepMatch] = []
        var pickedOffsets = Set<Int>()
        // 固定保留最早与最新两条命中，其余名额再按时间桶轮询填充。
        if limit >= 1, let first = candidates.first, pickedOffsets.insert(first.utf16Start).inserted {
            picked.append(first)
        }
        if limit >= 2, let last = candidates.last, pickedOffsets.insert(last.utf16Start).inserted {
            picked.append(last)
        }
        var round = 0
        while picked.count < limit {
            var addedThisRound = false
            for bIdx in 0..<bucketCount {
                guard round < buckets[bIdx].count else { continue }
                let item = buckets[bIdx][round]
                guard pickedOffsets.insert(item.utf16Start).inserted else { continue }
                picked.append(item)
                addedThisRound = true
                if picked.count >= limit { break }
            }
            if !addedThisRound { break }
            round += 1
        }
        return picked.sorted { $0.utf16Start < $1.utf16Start }
    }

    private static func formatPageDistributionSummary(
        pageHitCounts: [Int: Int],
        totalPageCount: Int
    ) -> String {
        guard !pageHitCounts.isEmpty, totalPageCount > 1 else { return "" }
        let sortedPages = pageHitCounts.keys.sorted()
        guard let firstPage = sortedPages.first, let lastPage = sortedPages.last else { return "" }
        let span = lastPage - firstPage + 1
        if span <= 4 {
            return sortedPages
                .map { "第\($0 + 1)页(\(pageHitCounts[$0] ?? 0))" }
                .joined(separator: "｜")
        }
        let segmentCount = min(4, span)
        var parts: [String] = []
        for seg in 0..<segmentCount {
            let segStart = firstPage + (seg * span) / segmentCount
            let segEnd = seg == segmentCount - 1
                ? lastPage
                : max(segStart, firstPage + ((seg + 1) * span) / segmentCount - 1)
            let count = (segStart...segEnd).reduce(0) { $0 + (pageHitCounts[$1] ?? 0) }
            guard count > 0 else { continue }
            if segStart == segEnd {
                parts.append("第\(segStart + 1)页(\(count))")
            } else {
                parts.append("第\(segStart + 1)–\(segEnd + 1)页(\(count))")
            }
        }
        return parts.joined(separator: "｜")
    }

    private static func clippedLineAroundMatch(
        _ line: String,
        matchRange: NSRange,
        maxLength: Int
    ) -> String {
        let nsLine = line as NSString
        guard nsLine.length > maxLength,
              matchRange.location != NSNotFound,
              matchRange.location < nsLine.length else {
            return line
        }
        let sideContext = max(GrepLimits.sideContextMinLength, (maxLength - matchRange.length) / 2)
        let start = UTF16Boundary.alignBackward(matchRange.location - sideContext, in: nsLine)
        let rawEnd = min(nsLine.length, matchRange.location + matchRange.length + sideContext)
        let end = rawEnd < nsLine.length
            ? UTF16Boundary.alignEndExcludingDanglingLead(rawEnd, in: nsLine, minEnd: start)
            : rawEnd
        let slice = UTF16Boundary.safeSubstring(in: nsLine, start: start, end: end)
        let prefix = start > 0 ? "…" : ""
        let suffix = end < nsLine.length ? "…" : ""
        return prefix + slice + suffix
    }

    private static func splitLinesWithUTF16Offsets(
        _ text: String
    ) -> [(text: String, utf16Start: Int)] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }
        var lines: [(text: String, utf16Start: Int)] = []
        var lineStart = 0
        var idx = 0

        while idx < nsText.length {
            if nsText.character(at: idx) == 0x000A {
                let len = idx - lineStart
                let line = nsText.substring(with: NSRange(location: lineStart, length: len))
                lines.append((text: line, utf16Start: lineStart))
                lineStart = idx + 1
            }
            idx += 1
        }
        if lineStart <= nsText.length {
            let len = nsText.length - lineStart
            if len > 0 || lines.isEmpty {
                let line = nsText.substring(with: NSRange(location: lineStart, length: len))
                lines.append((text: line, utf16Start: lineStart))
            }
        }
        return lines
    }
}
