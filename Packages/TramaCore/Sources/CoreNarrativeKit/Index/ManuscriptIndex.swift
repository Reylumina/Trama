import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 端侧轻量 BM25F 历史正文句窗检索（纯内存计算，零外部依赖、零网络调用）。
///
/// 仅在存在「未被当前发送窗口覆盖的早期正文」时工作，用于找回长篇早期（15%–30%）
/// 确立但已滑出编辑末尾窗口的地理、时间、物件与设定细节。
public enum ManuscriptIndex {

    private enum Config {
        static let entityFieldWeight = 3.5
        static let entityFieldB = 0.15
        static let bodyFieldWeight = 1.0
        static let bodyFieldB = 0.75

        static let instructionQueryWeight = 1.5
        static let explicitTermWeightWithInstruction = 0.8
        static let explicitTermWeightStandalone = 1.0

        static let bm25K1 = 1.5
        static let minScoreThreshold = 0.35

        /// 超过此 UTF-16 长度的无标点长段拆分为重叠窗口，避免单窗口挤占预算。
        static let longSpanThresholdUTF16 = 420
        static let longSpanSliceUTF16 = 280
        static let longSpanOverlapUTF16 = 40

        /// 未覆盖的早期正文需超过此字符数才触发历史 BM25 召回。
        static let minUncoveredHistoryChars = 80
    }

    /// 正文句窗双字段 BM25F 规格：窗口内命中的领域专名（`entities`）权重高于常规正文（`body`）；
    /// `entities` 为稀疏字段，采用较低长度归一化系数避免含多个专名的窗口被过度惩罚。
    public static let windowFieldSpecs: [BM25FEngine.FieldSpec] = [
        BM25FEngine.FieldSpec(name: "entities", weight: Config.entityFieldWeight, b: Config.entityFieldB),
        BM25FEngine.FieldSpec(name: "body", weight: Config.bodyFieldWeight, b: Config.bodyFieldB),
    ]

    /// 构造带查询侧权重的词元：用户指令线索词（`1.5`）高于高频在场实体名（`0.8`），避免主角名淹没指令核心线索。
    public static func weightedQueryTerms(
        queryTerms: [String],
        instructionText: String,
        domainTerms: Set<String>
    ) -> [BM25FEngine.QueryTerm] {
        var weighted: [BM25FEngine.QueryTerm] = []

        let cleanInstruction = instructionText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanInstruction.isEmpty {
            for token in tokenize(cleanInstruction, domainTerms: domainTerms) {
                weighted.append(BM25FEngine.QueryTerm(token: token, weight: Config.instructionQueryWeight))
            }
            for raw in cleanInstruction.components(
                separatedBy: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            ) {
                let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.count >= 2 && lower.count <= 6 && !CJKTokenizerCore.baseStopTokens.contains(lower) {
                    weighted.append(BM25FEngine.QueryTerm(token: lower, weight: Config.instructionQueryWeight))
                }
            }
        }

        let explicitTerms = queryTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
        if !explicitTerms.isEmpty {
            let explicitWeight = cleanInstruction.isEmpty
                ? Config.explicitTermWeightStandalone
                : Config.explicitTermWeightWithInstruction
            for token in tokenize(explicitTerms.joined(separator: " "), domainTerms: domainTerms) {
                weighted.append(BM25FEngine.QueryTerm(token: token, weight: explicitWeight))
            }
            for term in explicitTerms {
                let lower = term.lowercased()
                if !CJKTokenizerCore.baseStopTokens.contains(lower) {
                    weighted.append(BM25FEngine.QueryTerm(token: lower, weight: explicitWeight))
                }
            }
        }

        return BM25FEngine.deduplicateQueryTerms(weighted)
    }

    /// 相邻重叠窗去重（NMS）+ Token 预算裁剪：防止 3 句滑窗的共享高分句同时霸占全部召回名额。
    public static func selectExcerptsWithNMS(
        from scored: [Excerpt],
        maxResults: Int,
        maxTokens: Int
    ) -> [Excerpt] {
        guard !scored.isEmpty, maxResults > 0 else { return [] }
        let ranked = scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.index < $1.index
        }
        var picked: [Excerpt] = []
        for item in ranked {
            let overlapsPicked = picked.contains { abs($0.index - item.index) <= 1 }
            if overlapsPicked { continue }
            picked.append(item)
            if picked.count >= maxResults { break }
        }
        let ordered = picked.sorted { $0.index < $1.index }
        var selected: [Excerpt] = []
        var usedTokens = 0
        for item in ordered {
            let cost = TokenEstimator.estimate(item.text)
            if !selected.isEmpty && usedTokens + cost > maxTokens { continue }
            usedTokens += cost
            selected.append(item)
        }
        return selected
    }

    public struct Excerpt: Equatable, Sendable {
        public let index: Int
        public let text: String
        public let score: Double

        public init(index: Int, text: String, score: Double) {
            self.index = index
            self.text = text
            self.score = score
        }
    }

    public struct SentenceWindow: Equatable, Sendable {
        public let text: String
        public let utf16Start: Int
        public let utf16Length: Int

        public init(text: String, utf16Start: Int, utf16Length: Int) {
            self.text = text
            self.utf16Start = utf16Start
            self.utf16Length = utf16Length
        }
    }

    public struct GrepMatch: Equatable, Sendable {
        public let pageIndex: Int
        public let lineNumber: Int
        public let utf16Start: Int
        public let utf16Length: Int
        public let matchedText: String
        public let contextSnippet: String

        public init(
            pageIndex: Int,
            lineNumber: Int,
            utf16Start: Int,
            utf16Length: Int,
            matchedText: String,
            contextSnippet: String
        ) {
            self.pageIndex = pageIndex
            self.lineNumber = lineNumber
            self.utf16Start = utf16Start
            self.utf16Length = utf16Length
            self.matchedText = matchedText
            self.contextSnippet = contextSnippet
        }
    }

    public struct GrepSearchResult: Equatable, Sendable {
        public let matches: [GrepMatch]
        public let totalMatchCount: Int
        public let regexError: String?
        public let pageDistributionSummary: String

        public init(
            matches: [GrepMatch],
            totalMatchCount: Int,
            regexError: String?,
            pageDistributionSummary: String = ""
        ) {
            self.matches = matches
            self.totalMatchCount = totalMatchCount
            self.regexError = regexError
            self.pageDistributionSummary = pageDistributionSummary
        }
    }

    /// 按页缓存分词、句窗、双字段（`entities` + `body`）与文档频率的增量 BM25F 索引：
    /// 正文尾页改动时仅重算受影响页，其余页直接命中缓存。
    public struct IncrementalBM25Index: Sendable {
        private struct CachedPage: Sendable {
            let pageIndex: Int
            let contentHash: String
            let domainHash: String
            let utf16Start: Int
            let utf16Length: Int
            let windows: [SentenceWindow]
            let windowBodyTokens: [[String]]
            let windowEntityTokens: [[String]]
            let tokenToWindows: [String: [Int]]
            let pageDF: [String: Int]
            let pageBodyTokenCount: Int
            let pageEntityTokenCount: Int
            let pageNonEmptyEntityWindows: Int
        }

        private var cachedPages: [Int: CachedPage] = [:]

        public init() {}

        public var cachedPageCount: Int { cachedPages.count }

        /// 返回 `true` 表示该页内容、偏移或专名词典发生变更并已重算；返回 `false` 表示命中缓存跳过重分词。
        /// 若正文未变、仅 `domainTerms` 变化，则复用已分词的 `windows` 与 `windowBodyTokens`，只重扫专名字段。
        @discardableResult
        public mutating func updatePage(
            index: Int,
            text: String,
            utf16Start: Int,
            domainTerms: Set<String> = []
        ) -> Bool {
            let hash = ContentHash.of(text)
            let sortedTerms = ManuscriptIndex.sortedDomainTerms(domainTerms)
            let domainHash = sortedTerms.isEmpty
                ? ""
                : ContentHash.of(sortedTerms.joined(separator: "\u{1F}"))
            if let existing = cachedPages[index],
               existing.contentHash == hash,
               existing.domainHash == domainHash,
               existing.utf16Start == utf16Start {
                return false
            }

            let baseData: (windows: [SentenceWindow], windowBodyTokens: [[String]], pageBodyTokenCount: Int)
            if let existing = cachedPages[index], existing.contentHash == hash {
                baseData = (existing.windows, existing.windowBodyTokens, existing.pageBodyTokenCount)
            } else {
                baseData = Self.buildPageWindowsAndTokens(from: text)
            }

            let stats = Self.collectPageWindowStats(
                windows: baseData.windows,
                windowBodyTokens: baseData.windowBodyTokens,
                sortedTerms: sortedTerms
            )

            cachedPages[index] = CachedPage(
                pageIndex: index,
                contentHash: hash,
                domainHash: domainHash,
                utf16Start: utf16Start,
                utf16Length: (text as NSString).length,
                windows: baseData.windows,
                windowBodyTokens: baseData.windowBodyTokens,
                windowEntityTokens: stats.windowEntityTokens,
                tokenToWindows: stats.tokenToWindows,
                pageDF: stats.pageDF,
                pageBodyTokenCount: baseData.pageBodyTokenCount,
                pageEntityTokenCount: stats.pageEntityTokenCount,
                pageNonEmptyEntityWindows: stats.pageNonEmptyEntityWindows
            )
            return true
        }

        private static func buildPageWindowsAndTokens(
            from text: String
        ) -> (windows: [SentenceWindow], windowBodyTokens: [[String]], pageBodyTokenCount: Int) {
            let windows = ManuscriptIndex.buildSentenceWindows(from: text).map {
                SentenceWindow(text: $0.text, utf16Start: $0.utf16Start, utf16Length: $0.utf16Length)
            }
            let bodies = CJKTokenizerCore.tokenizeBatch(windows.map(\.text))
            var bodyCount = 0
            for tokens in bodies {
                bodyCount += tokens.count
            }
            return (windows, bodies, bodyCount)
        }

        private static func collectPageWindowStats(
            windows: [SentenceWindow],
            windowBodyTokens: [[String]],
            sortedTerms: [String]
        ) -> (
            windowEntityTokens: [[String]],
            tokenToWindows: [String: [Int]],
            pageDF: [String: Int],
            pageEntityTokenCount: Int,
            pageNonEmptyEntityWindows: Int
        ) {
            var windowEntityTokens: [[String]] = []
            windowEntityTokens.reserveCapacity(windows.count)
            var tokenToWindows: [String: [Int]] = [:]
            var pageDF: [String: Int] = [:]
            var pageEntityTokenCount = 0
            var pageNonEmptyEntityWindows = 0

            for (localIdx, window) in windows.enumerated() {
                let entityTokens = ManuscriptIndex.extractDomainTermMatches(
                    in: window.text,
                    sortedTerms: sortedTerms
                )
                windowEntityTokens.append(entityTokens)
                pageEntityTokenCount += entityTokens.count
                if !entityTokens.isEmpty { pageNonEmptyEntityWindows += 1 }
                let seenInWindow = Set(windowBodyTokens[localIdx]).union(entityTokens)
                for token in seenInWindow {
                    pageDF[token, default: 0] += 1
                    tokenToWindows[token, default: []].append(localIdx)
                }
            }
            return (windowEntityTokens, tokenToWindows, pageDF, pageEntityTokenCount, pageNonEmptyEntityWindows)
        }

        public mutating func removePages(from startIndex: Int) {
            for key in cachedPages.keys where key >= startIndex {
                cachedPages.removeValue(forKey: key)
            }
        }

        public func recall(
            queryTerms: [String],
            instructionText: String = "",
            domainTerms: Set<String> = [],
            causalLimit: Int? = nil,
            minUTF16Offset: Int = 0,
            excludeTrailingUTF16: Int = 0,
            maxResults: Int = 3,
            maxTokens: Int = 600
        ) -> [Excerpt] {
            guard !cachedPages.isEmpty else { return [] }
            let sortedPages = cachedPages.keys.sorted().compactMap { cachedPages[$0] }
            let maxIndexedEnd = sortedPages.map { $0.utf16Start + $0.utf16Length }.max() ?? 0
            let upperBound = causalLimit.map { min($0, maxIndexedEnd) } ?? maxIndexedEnd
            let effectiveLimit: Int?
            if excludeTrailingUTF16 > 0 {
                effectiveLimit = max(0, upperBound - excludeTrailingUTF16)
            } else {
                effectiveLimit = causalLimit
            }

            let weightedQuery = ManuscriptIndex.weightedQueryTerms(
                queryTerms: queryTerms,
                instructionText: instructionText,
                domainTerms: domainTerms
            )
            guard !weightedQuery.isEmpty else { return [] }
            let queryTokenSet = Set(weightedQuery.map(\.token))

            var accumulator = BM25ScanAccumulator()

            for page in sortedPages {
                if let limit = effectiveLimit, page.utf16Start >= limit { break }
                let pageEnd = page.utf16Start + page.utf16Length
                if minUTF16Offset > 0, pageEnd <= minUTF16Offset { continue }
                let fullPageIncluded = (effectiveLimit == nil || pageEnd <= (effectiveLimit ?? pageEnd))
                    && minUTF16Offset <= page.utf16Start

                if fullPageIncluded {
                    accumulator.accumulateFullPage(page, queryTokenSet: queryTokenSet)
                } else {
                    accumulator.collectPartialPage(
                        page,
                        minUTF16Offset: minUTF16Offset,
                        effectiveLimit: effectiveLimit,
                        queryTokenSet: queryTokenSet
                    )
                }
            }

            guard accumulator.totalDocCount > 0, !accumulator.matchedCandidates.isEmpty else { return [] }
            let stats = BM25FEngine.CorpusStats(
                documentCount: accumulator.totalDocCount,
                fieldTokenTotals: [
                    "entities": accumulator.totalEntityTokens,
                    "body": accumulator.totalBodyTokens,
                ],
                fieldNonEmptyCounts: [
                    "entities": accumulator.nonEmptyEntityDocs,
                    "body": accumulator.totalDocCount,
                ],
                documentFrequencies: accumulator.globalDF,
                fieldSpecs: ManuscriptIndex.windowFieldSpecs
            )

            let scored: [Excerpt] = accumulator.matchedCandidates.compactMap { item in
                scoreCandidateWindow(
                    item: item,
                    queryTokenSet: queryTokenSet,
                    weightedQuery: weightedQuery,
                    stats: stats,
                    totalDocCount: accumulator.totalDocCount
                )
            }

            return ManuscriptIndex.selectExcerptsWithNMS(
                from: scored,
                maxResults: maxResults,
                maxTokens: maxTokens
            )
        }

        private struct BM25ScanAccumulator {
            var totalDocCount = 0
            var totalBodyTokens = 0
            var totalEntityTokens = 0
            var nonEmptyEntityDocs = 0
            var globalDF: [String: Int] = [:]
            var matchedCandidates: [(globalIndex: Int, text: String, bodyTokens: [String], entityTokens: [String])] = []

            mutating func accumulateFullPage(
                _ page: CachedPage,
                queryTokenSet: Set<String>
            ) {
                let pageBaseIndex = totalDocCount
                totalDocCount += page.windows.count
                totalBodyTokens += page.pageBodyTokenCount
                totalEntityTokens += page.pageEntityTokenCount
                nonEmptyEntityDocs += page.pageNonEmptyEntityWindows

                var hitWindowIndices = Set<Int>()
                for token in queryTokenSet {
                    if let count = page.pageDF[token], count > 0 {
                        globalDF[token, default: 0] += count
                        if let indices = page.tokenToWindows[token] {
                            hitWindowIndices.formUnion(indices)
                        }
                    }
                }
                // 倒排窗口索引剪枝：仅收集至少命中一个查询词的窗口。
                guard !hitWindowIndices.isEmpty else { return }
                for localIdx in hitWindowIndices.sorted() {
                    let window = page.windows[localIdx]
                    matchedCandidates.append((
                        globalIndex: pageBaseIndex + localIdx,
                        text: window.text,
                        bodyTokens: page.windowBodyTokens[localIdx],
                        entityTokens: page.windowEntityTokens[localIdx]
                    ))
                }
            }

            mutating func collectPartialPage(
                _ page: CachedPage,
                minUTF16Offset: Int,
                effectiveLimit: Int?,
                queryTokenSet: Set<String>
            ) {
                for (localIdx, window) in page.windows.enumerated() {
                    let globalWindowStart = page.utf16Start + window.utf16Start
                    let globalWindowEnd = globalWindowStart + window.utf16Length
                    if minUTF16Offset > 0, globalWindowStart < minUTF16Offset { continue }
                    if let limit = effectiveLimit, globalWindowEnd > limit { continue }

                    let globalIndex = totalDocCount
                    totalDocCount += 1
                    let bodyTokens = page.windowBodyTokens[localIdx]
                    let entityTokens = page.windowEntityTokens[localIdx]
                    totalBodyTokens += bodyTokens.count
                    totalEntityTokens += entityTokens.count
                    if !entityTokens.isEmpty { nonEmptyEntityDocs += 1 }

                    let matchedTokens = Set(bodyTokens.filter { queryTokenSet.contains($0) })
                        .union(entityTokens.filter { queryTokenSet.contains($0) })
                    guard !matchedTokens.isEmpty else { continue }
                    for token in matchedTokens {
                        globalDF[token, default: 0] += 1
                    }
                    matchedCandidates.append((
                        globalIndex: globalIndex,
                        text: window.text,
                        bodyTokens: bodyTokens,
                        entityTokens: entityTokens
                    ))
                }
            }
        }

        private func scoreCandidateWindow(
            item: (globalIndex: Int, text: String, bodyTokens: [String], entityTokens: [String]),
            queryTokenSet: Set<String>,
            weightedQuery: [BM25FEngine.QueryTerm],
            stats: BM25FEngine.CorpusStats,
            totalDocCount: Int
        ) -> Excerpt? {
            var bodyTF: [String: Int] = [:]
            for t in item.bodyTokens where queryTokenSet.contains(t) { bodyTF[t, default: 0] += 1 }
            var entityTF: [String: Int] = [:]
            for t in item.entityTokens where queryTokenSet.contains(t) { entityTF[t, default: 0] += 1 }
            guard !bodyTF.isEmpty || !entityTF.isEmpty else { return nil }

            let recencyBias = totalDocCount > 1
                ? Double(item.globalIndex) / Double(totalDocCount - 1)
                : 0.0
            guard let score = BM25FEngine.score(
                termFrequencies: [
                    "entities": entityTF,
                    "body": bodyTF,
                ],
                fieldLengths: [
                    "entities": item.entityTokens.count,
                    "body": item.bodyTokens.count,
                ],
                queryTerms: weightedQuery,
                stats: stats,
                fieldSpecs: ManuscriptIndex.windowFieldSpecs,
                k1: Config.bm25K1,
                minScore: Config.minScoreThreshold,
                recencyBias: recencyBias
            ) else { return nil }
            return Excerpt(index: item.globalIndex, text: item.text, score: score)
        }
    }

    /// 从正文中扣除 `activeWindowText` 覆盖的末尾部分，并按 `causalLimit` 截断后续内容，再用 BM25F 检索相关的早期句窗。
    public static func recallHistoricalExcerpts(
        fullManuscript: String,
        activeWindowText: String,
        queryTerms: [String],
        instructionText: String = "",
        domainTerms: Set<String> = [],
        causalLimit: Int? = nil,
        maxResults: Int = 3,
        maxTokens: Int = 600
    ) -> [Excerpt] {
        let prefix = uncoveredHistoryPrefix(
            fullManuscript: fullManuscript,
            activeWindowText: activeWindowText,
            causalLimit: causalLimit
        )
        guard !prefix.isEmpty else { return [] }

        let windows = buildSentenceWindows(from: prefix)
        guard !windows.isEmpty else { return [] }

        let weightedQuery = weightedQueryTerms(
            queryTerms: queryTerms,
            instructionText: instructionText,
            domainTerms: domainTerms
        )
        guard !weightedQuery.isEmpty else { return [] }

        let sortedTerms = sortedDomainTerms(domainTerms)
        let totalWindows = windows.count
        let bodyTokenLists = CJKTokenizerCore.tokenizeBatch(windows.map(\.text))
        let documents: [BM25FEngine.Document<Int>] = windows.enumerated().map { idx, window in
            let entityTokens = extractDomainTermMatches(in: window.text, sortedTerms: sortedTerms)
            let recency = totalWindows > 1 ? Double(idx) / Double(totalWindows - 1) : 0.0
            return BM25FEngine.Document(
                id: idx,
                fields: [
                    "entities": entityTokens,
                    "body": bodyTokenLists[idx],
                ],
                recencyBias: recency
            )
        }

        let hits = BM25FEngine.InvertedIndex(
            documents: documents,
            fieldSpecs: windowFieldSpecs
        ).search(
            queryTerms: weightedQuery,
            k1: Config.bm25K1,
            minScore: Config.minScoreThreshold,
            limit: max(maxResults * 2, maxResults + 2)
        )
        guard !hits.isEmpty else { return [] }

        let scored = hits.map { Excerpt(index: $0.id, text: windows[$0.id].text, score: $0.score) }
        return selectExcerptsWithNMS(
            from: scored,
            maxResults: maxResults,
            maxTokens: maxTokens
        )
    }

    /// 将正文切分为重叠的 3 句滑动窗口并记录精确 UTF-16 起止范围；无句读长段回退为定长字符窗口。
    public static func buildSentenceWindows(
        from text: String,
        windowSentences: Int = 3,
        stride: Int = 2
    ) -> [(text: String, utf16Start: Int, utf16Length: Int)] {
        let nsText = text as NSString
        guard nsText.length > 0 else { return [] }

        var rawSpans: [NSRange] = []
        var currentStart = 0
        var idx = 0

        func flushSpan(upTo end: Int) {
            guard end > currentStart else { return }
            let span = NSRange(location: currentStart, length: end - currentStart)
            let trimmed = nsText.substring(with: span).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawSpans.append(span)
            }
            currentStart = end
        }

        let terminators: Set<unichar> = [0x3002, 0xFF01, 0xFF1F, 0x0021, 0x003F] // 。！？!?
        let closingQuotes: Set<unichar> = [0x201D, 0x300D, 0x300F, 0x0022]

        while idx < nsText.length {
            let ch = nsText.character(at: idx)
            if ch == 0x000A {
                flushSpan(upTo: idx)
                currentStart = idx + 1
                idx += 1
                continue
            }
            if terminators.contains(ch) {
                var end = idx + 1
                while end < nsText.length, closingQuotes.contains(nsText.character(at: end)) {
                    end += 1
                }
                flushSpan(upTo: end)
                idx = end
                continue
            }
            idx += 1
        }
        flushSpan(upTo: nsText.length)

        // 展平过长无标点段落，避免单个窗口过大挤占上下文预算。
        var normalizedSpans: [NSRange] = []
        for span in rawSpans {
            if span.length <= Config.longSpanThresholdUTF16 {
                normalizedSpans.append(span)
            } else {
                var offset = span.location
                let endLimit = span.location + span.length
                while offset < endLimit {
                    var sliceLen = min(Config.longSpanSliceUTF16, endLimit - offset)
                    if offset + sliceLen < endLimit, sliceLen > 1 {
                        sliceLen = max(1, UTF16Boundary.alignBackward(offset + sliceLen, in: nsText) - offset)
                    }
                    normalizedSpans.append(NSRange(location: offset, length: sliceLen))
                    if offset + sliceLen >= endLimit { break }
                    let rawNext = offset + max(1, sliceLen - Config.longSpanOverlapUTF16)
                    offset = rawNext < endLimit
                        ? max(offset + 1, UTF16Boundary.alignBackward(rawNext, in: nsText))
                        : rawNext
                }
            }
        }

        guard !normalizedSpans.isEmpty else { return [] }
        let winSize = max(1, windowSentences)
        let step = max(1, stride)
        var windows: [(text: String, utf16Start: Int, utf16Length: Int)] = []

        if normalizedSpans.count <= winSize {
            let start = normalizedSpans[0].location
            let end = normalizedSpans[normalizedSpans.count - 1].location
                + normalizedSpans[normalizedSpans.count - 1].length
            let combined = NSRange(location: start, length: max(0, end - start))
            let slice = nsText.substring(with: combined).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty {
                windows.append((text: slice, utf16Start: combined.location, utf16Length: combined.length))
            }
            return windows
        }

        var cursor = 0
        while cursor < normalizedSpans.count {
            let endIdx = min(normalizedSpans.count - 1, cursor + winSize - 1)
            let start = normalizedSpans[cursor].location
            let end = normalizedSpans[endIdx].location + normalizedSpans[endIdx].length
            let combined = NSRange(location: start, length: max(0, end - start))
            let slice = nsText.substring(with: combined).trimmingCharacters(in: .whitespacesAndNewlines)
            if !slice.isEmpty {
                windows.append((text: slice, utf16Start: combined.location, utf16Length: combined.length))
            }
            if endIdx == normalizedSpans.count - 1 { break }
            cursor += step
        }
        return windows
    }

    /// 无索引直查分页原稿：在匹配与提取上下文前按 `causalLimit` 截断，避免泄露后续章节正文。
    public static func grepManuscript(
        pages: [String],
        pattern: String,
        contextLines: Int = 1,
        regex: Bool = false,
        causalLimit: Int? = nil,
        maxMatches: Int = 12
    ) -> [GrepMatch] {
        grepManuscriptDetailed(
            pages: pages,
            pattern: pattern,
            contextLines: contextLines,
            regex: regex,
            causalLimit: causalLimit,
            maxMatches: maxMatches
        ).matches
    }


    // MARK: - 内部切分与分词

    private static func uncoveredHistoryPrefix(
        fullManuscript: String,
        activeWindowText: String,
        causalLimit: Int?
    ) -> String {
        let ns = fullManuscript as NSString
        let causalText: String
        if let limit = causalLimit, limit >= 0, limit <= ns.length {
            if limit == 0 {
                return ""
            }
            causalText = UTF16Boundary.safePrefix(ns, upTo: limit).text
        } else {
            causalText = fullManuscript
        }
        let fullCount = causalText.count
        let activeCount = activeWindowText.count
        guard fullCount > activeCount + Config.minUncoveredHistoryChars else { return "" }
        guard activeCount == 0 || causalText.hasSuffix(activeWindowText) else {
            return causalText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let endIndex = causalText.index(causalText.endIndex, offsetBy: -activeCount)
        return String(causalText[..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
