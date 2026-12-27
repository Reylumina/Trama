import CoreContextKit
import CoreTextKit
import Foundation

/// 章节下的自然段。章号与全局段号均为 1-based。
public struct ParagraphChunk: Identifiable, Equatable, Sendable {
    public let id: Int
    public let chapterNumber: Int
    public let text: String
    public let utf16Range: NSRange
    public let estimatedTokens: Int

    public var paragraphNumber: Int { id }
}

/// 按 ChapterScanner 切分得到的章节块。
public struct ChapterChunk: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String
    public let startParagraph: Int
    public let endParagraph: Int
    public let characterCount: Int
    public let utf16Range: NSRange
    public let paragraphs: [ParagraphChunk]

    public var chapterNumber: Int { id }

    private static var chineseChapterPrefixRegex: Regex<Substring> {
        #/^\s*第\s*[0-9０-９零〇一二三四五六七八九十百千万两]+\s*[章节回幕集话折卷部篇辑]\s*[·•・:：\-—－]?\s*/#
    }
    private static var latinChapterPrefixRegex: Regex<Substring> {
        #/(?i)^\s*(?:Chapter|Part|Act|Book|Volume|Episode|Section)\s+[0-9IVXLCDMivxlcdm\-]+\s*[:：\-—]?\s*/#
    }

    /// 去掉「第十二章」「Chapter 12」等结构前缀后的场景标题，用于位置标注。
    public var displayTitle: String {
        var clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        clean = clean.replacing(Self.chineseChapterPrefixRegex, with: "")
        clean = clean.replacing(Self.latinChapterPrefixRegex, with: "")
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            let fallback = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return fallback.isEmpty ? "正文" : fallback
        }
        return clean
    }
}

/// 章节内由显式场景分隔段切开的连续场景；分隔段本身不归属任何场景。
public struct SceneChunk: Identifiable, Equatable, Sendable {
    public let chapterNumber: Int
    public let sceneIndex: Int
    public let startParagraph: Int
    public let endParagraph: Int
    public let estimatedTokens: Int

    public var id: String { "\(chapterNumber)-\(sceneIndex)" }
}

/// 一段可直接放入提示词的完整召回原文块。
public struct RecalledPassage: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterNumber: Int
    public let chapterTitle: String
    public let startParagraph: Int
    public let endParagraph: Int
    public let text: String
    public let score: Double
    public let estimatedTokens: Int

    public init(
        id: String,
        chapterNumber: Int,
        chapterTitle: String,
        startParagraph: Int,
        endParagraph: Int,
        text: String,
        score: Double,
        estimatedTokens: Int
    ) {
        self.id = id
        self.chapterNumber = chapterNumber
        self.chapterTitle = chapterTitle
        self.startParagraph = startParagraph
        self.endParagraph = endParagraph
        self.text = text
        self.score = score
        self.estimatedTokens = estimatedTokens
    }

    public var locationLabel: String {
        let range = startParagraph == endParagraph
            ? "第 \(startParagraph) 段"
            : "第 \(startParagraph)–\(endParagraph) 段"
        return "【第 \(chapterNumber) 章 · \(chapterTitle)（\(range)）】"
    }

    public var formatted: String {
        locationLabel + "\n" + text
    }
}

/// 工具检索命中摘要。
public struct ManuscriptSearchHit: Identifiable, Equatable, Sendable {
    public let id: Int
    public let chapterNumber: Int
    public let chapterTitle: String
    public let paragraphNumber: Int
    public let preview: String
    public let score: Double
    public let reason: String
}

/// 全书段落级完整正文召回索引。
///
/// 所有章节与段落都严格来自 `continuationAnchor` 之前的正文前缀，后续章节不会进入索引。
public struct ManuscriptRecallIndex: Sendable {
    public let sourceText: String
    public let effectiveUTF16Length: Int
    public let chapters: [ChapterChunk]
    public let paragraphs: [ParagraphChunk]
    public let scenes: [SceneChunk]

    public let chapterByNumber: [Int: ChapterChunk]
    public let paragraphByNumber: [Int: ParagraphChunk]
    public let sceneByParagraphNumber: [Int: SceneChunk]
    public let titleTokensByChapter: [Int: [String]]
    public let bodyTokensByParagraph: [Int: [String]]
    let lowercasedTitleByChapter: [Int: String]
    let lowercasedBodyByParagraph: [Int: String]
    let bm25Index: BM25FEngine.InvertedIndex<Int>

    public static let titleFieldSpec = BM25FEngine.FieldSpec(name: "title", weight: 3.0, b: 0.35)
    public static let bodyFieldSpec = BM25FEngine.FieldSpec(name: "body", weight: 1.0, b: 0.75)
    public static let highConfidenceScoreFloor = 3.0
    public static let literalFallbackScore = 1.0
    public static let bodySignalBoost = 1.0
    public static let titleSignalBoost = 0.35
    public static let relativeCandidateScoreFloor = 0.35
    public static let contextMarginParagraphs = 1

    // MARK: - 构造

    public init(manuscript: String, continuationAnchor: Int? = nil, causalLimit: Int? = nil) {
        let fullLength = (manuscript as NSString).length
        let anchorLimit = continuationAnchor.map { max(0, min($0, fullLength)) } ?? fullLength
        let limit = causalLimit.map { max(0, min($0, anchorLimit)) } ?? anchorLimit
        let prefix = Self.causalPrefix(of: manuscript, limitUTF16: limit)
        self.init(causalPrefix: prefix)
    }

    public init(causalPrefix: String) {
        let ns = causalPrefix as NSString
        self.sourceText = causalPrefix
        self.effectiveUTF16Length = ns.length

        var defs: [(title: String, start: Int, bodyStart: Int)] = []
        let scanned = ChapterScanner.scan(causalPrefix)
        if scanned.isEmpty {
            defs = [("正文", 0, 0)]
        } else {
            let firstLocation = max(0, min(scanned[0].location, ns.length))
            let prelude = ns.substring(to: firstLocation)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prelude.isEmpty {
                defs.append(("开篇", 0, 0))
            }
            for item in scanned {
                let location = max(0, min(item.location, ns.length))
                let lineRange = location < ns.length
                    ? ns.lineRange(for: NSRange(location: location, length: 0))
                    : NSRange(location: ns.length, length: 0)
                let bodyStart = min(ns.length, lineRange.location + lineRange.length)
                defs.append((item.title, location, bodyStart))
            }
        }

        var builtChapters: [ChapterChunk] = []
        var builtParagraphs: [ParagraphChunk] = []
        var nextParagraphNumber = 1

        for (offset, def) in defs.enumerated() {
            let chapterNumber = offset + 1
            let chapterStart = def.start
            let chapterEnd = offset + 1 < defs.count ? defs[offset + 1].start : ns.length
            let bodyEnd = max(def.bodyStart, min(chapterEnd, ns.length))
            var localParagraphs: [ParagraphChunk] = []

            var cursor = def.bodyStart
            while cursor < bodyEnd {
                let lineRange = ns.lineRange(for: NSRange(location: cursor, length: 0))
                let boundedEnd = min(lineRange.location + lineRange.length, bodyEnd)
                let boundedRange = NSRange(
                    location: lineRange.location,
                    length: max(0, boundedEnd - lineRange.location)
                )
                let contentRange = Self.trimmedRange(in: ns, range: boundedRange)
                if contentRange.length > 0 {
                    let text = ns.substring(with: contentRange)
                    let paragraph = ParagraphChunk(
                        id: nextParagraphNumber,
                        chapterNumber: chapterNumber,
                        text: text,
                        utf16Range: contentRange,
                        estimatedTokens: max(1, TokenEstimator.estimate(text))
                    )
                    localParagraphs.append(paragraph)
                    builtParagraphs.append(paragraph)
                    nextParagraphNumber += 1
                }
                let next = lineRange.location + max(1, lineRange.length)
                if next <= cursor { break }
                cursor = next
            }

            let safeStart = max(0, min(chapterStart, ns.length))
            let safeEnd = max(safeStart, min(chapterEnd, ns.length))
            let chapterCharacterCount = Self.characterCount(in: ns, range: NSRange(location: safeStart, length: safeEnd - safeStart))
            builtChapters.append(ChapterChunk(
                id: chapterNumber,
                title: def.title,
                startParagraph: localParagraphs.first?.paragraphNumber ?? 0,
                endParagraph: localParagraphs.last?.paragraphNumber ?? 0,
                characterCount: chapterCharacterCount,
                utf16Range: NSRange(location: safeStart, length: safeEnd - safeStart),
                paragraphs: localParagraphs
            ))
        }

        self.chapters = builtChapters
        self.paragraphs = builtParagraphs
        let builtScenes = builtChapters.flatMap { Self.sceneChunks(in: $0) }
        self.scenes = builtScenes
        self.chapterByNumber = Dictionary(uniqueKeysWithValues: builtChapters.map { ($0.id, $0) })
        self.paragraphByNumber = Dictionary(uniqueKeysWithValues: builtParagraphs.map { ($0.id, $0) })
        var sceneLookup: [Int: SceneChunk] = [:]
        for scene in builtScenes where scene.startParagraph <= scene.endParagraph {
            for number in scene.startParagraph...scene.endParagraph {
                sceneLookup[number] = scene
            }
        }
        self.sceneByParagraphNumber = sceneLookup

        var titles: [Int: [String]] = [:]
        var lowerTitles: [Int: String] = [:]
        let titleTokenLists = CJKTokenizerCore.tokenizeBatch(
            builtChapters.map(\.title),
            stopTokens: ManuscriptTokenizer.stopTokens
        )
        for (idx, chapter) in builtChapters.enumerated() {
            titles[chapter.id] = titleTokenLists[idx]
            lowerTitles[chapter.id] = (chapter.title + "\n" + chapter.displayTitle).lowercased()
        }
        self.titleTokensByChapter = titles
        self.lowercasedTitleByChapter = lowerTitles

        var bodies: [Int: [String]] = [:]
        var lowerBodies: [Int: String] = [:]
        let bodyTokenLists = CJKTokenizerCore.tokenizeBatch(
            builtParagraphs.map(\.text),
            stopTokens: ManuscriptTokenizer.stopTokens
        )
        for (idx, paragraph) in builtParagraphs.enumerated() {
            bodies[paragraph.id] = bodyTokenLists[idx]
            lowerBodies[paragraph.id] = paragraph.text.lowercased()
        }
        self.bodyTokensByParagraph = bodies
        self.lowercasedBodyByParagraph = lowerBodies
        let documents = builtParagraphs.map { paragraph in
            BM25FEngine.Document(
                id: paragraph.paragraphNumber,
                fields: [
                    "title": titles[paragraph.chapterNumber] ?? [],
                    "body": bodies[paragraph.paragraphNumber] ?? [],
                ]
            )
        }
        self.bm25Index = BM25FEngine.InvertedIndex(
            documents: documents,
            fieldSpecs: [Self.titleFieldSpec, Self.bodyFieldSpec]
        )
    }

    private static func sceneChunks(in chapter: ChapterChunk) -> [SceneChunk] {
        var result: [SceneChunk] = []
        var sceneStart: Int?
        var sceneEnd: Int?
        var sceneTokens = 0
        var sceneIndex = 0

        func flushScene() {
            guard let start = sceneStart, let end = sceneEnd else { return }
            sceneIndex += 1
            result.append(SceneChunk(
                chapterNumber: chapter.chapterNumber,
                sceneIndex: sceneIndex,
                startParagraph: start,
                endParagraph: end,
                estimatedTokens: sceneTokens
            ))
            sceneStart = nil
            sceneEnd = nil
            sceneTokens = 0
        }

        for paragraph in chapter.paragraphs {
            if isSceneBreakSeparator(paragraph.text) {
                flushScene()
                continue
            }
            if sceneStart == nil {
                sceneStart = paragraph.paragraphNumber
            }
            sceneEnd = paragraph.paragraphNumber
            sceneTokens += paragraph.estimatedTokens
        }
        flushScene()
        return result
    }

    private static func isSceneBreakSeparator(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let compact = trimmed.filter { !$0.isWhitespace }
        guard !compact.isEmpty else { return false }
        // 连续 4 个及以上省略号作为显式场景分隔线；短促省略号与对白标点保留在当前场景内。
        if compact.count >= 4, compact.allSatisfy({ $0 == "…" }) {
            return true
        }
        let narrativeBeatCharacters = Set("…—？！?!。，、；：\"'“”‘’「」『』()（）【】[]《》")
        if compact.allSatisfy({ narrativeBeatCharacters.contains($0) }) {
            return false
        }
        let dividerSymbols = Set("*-=_~·•・◇◆★☆✦✧※§#")
        let nonDivider = compact.contains { !dividerSymbols.contains($0) }
        guard !nonDivider else { return false }
        return compact.count >= 3 || (compact.count >= 1 && Set(compact).count == 1 && "◇◆★☆✦✧※§".contains(compact.first!))
    }

    // MARK: - 因果截断与查询

    public static func causalPrefix(of manuscript: String, before anchor: Int?) -> String {
        let ns = manuscript as NSString
        let limit = anchor.map { max(0, min($0, ns.length)) } ?? ns.length
        return causalPrefix(of: manuscript, limitUTF16: limit)
    }

    private static func causalPrefix(of manuscript: String, limitUTF16: Int) -> String {
        let ns = manuscript as NSString
        let clamped = max(0, min(limitUTF16, ns.length))
        guard clamped > 0 else { return "" }
        guard clamped < ns.length else { return manuscript }
        let safeEnd = UTF16Boundary.alignBackward(clamped, in: ns)
        return ns.substring(to: safeEnd)
    }

    public func tableOfContents(maxChapters: Int = 160) -> String {
        guard !chapters.isEmpty else { return "【全书章节目录】\n（暂无已写章节）" }
        let shown = min(chapters.count, max(1, maxChapters))
        var lines: [String] = [
            "【全书章节目录｜共 \(chapters.count) 章，已写至第 \(paragraphs.last?.paragraphNumber ?? 0) 段】"
        ]
        for chapter in chapters.prefix(shown) {
            if chapter.startParagraph > 0 {
                let range = chapter.startParagraph == chapter.endParagraph
                    ? "第 \(chapter.startParagraph) 段"
                    : "第 \(chapter.startParagraph)–\(chapter.endParagraph) 段"
                lines.append("\(chapter.chapterNumber). \(chapter.displayTitle)（\(range)）")
            } else {
                lines.append("\(chapter.chapterNumber). \(chapter.displayTitle)")
            }
        }
        if shown < chapters.count {
            lines.append("…其余 \(chapters.count - shown) 章未列出，可用工具按章号精读。")
        }
        return lines.joined(separator: "\n")
    }

    public func chapter(_ oneBasedIndex: Int) -> ChapterChunk? {
        chapterByNumber[oneBasedIndex]
    }

    public func paragraph(_ oneBasedNumber: Int) -> ParagraphChunk? {
        paragraphByNumber[oneBasedNumber]
    }

    public func scene(containing paragraphNumber: Int) -> SceneChunk? {
        sceneByParagraphNumber[paragraphNumber]
    }

    public func paragraphs(in range: ClosedRange<Int>) -> [ParagraphChunk] {
        var result: [ParagraphChunk] = []
        result.reserveCapacity(range.count)
        for number in range {
            guard let paragraph = paragraphByNumber[number] else { continue }
            result.append(paragraph)
        }
        return result
    }

    // MARK: - 文本工具

    private static func trimmedRange(in ns: NSString, range: NSRange) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        while start < end, isTrimmedWhitespace(ns.character(at: start)) {
            start += 1
        }
        while end > start, isTrimmedWhitespace(ns.character(at: end - 1)) {
            end -= 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func isTrimmedWhitespace(_ unit: unichar) -> Bool {
        unit == 0x0009 || unit == 0x000A || unit == 0x000D || unit == 0x0020 || unit == 0x3000
    }

    private static func characterCount(in ns: NSString, range: NSRange) -> Int {
        guard range.length > 0 else { return 0 }
        var count = 0
        var idx = range.location
        let end = range.location + range.length
        while idx < end {
            let seq = ns.rangeOfComposedCharacterSequence(at: idx)
            let next = seq.location + max(1, seq.length)
            count += 1
            idx = next
        }
        return count
    }

    public static func preview(of text: String, limit: Int) -> String {
        let compact = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard compact.count > limit else { return compact }
        let end = compact.index(compact.startIndex, offsetBy: limit)
        return String(compact[..<end]) + "…"
    }
}
