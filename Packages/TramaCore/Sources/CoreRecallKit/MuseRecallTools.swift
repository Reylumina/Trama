import CoreContextKit
import CoreLLMKit
import CoreModelKit
import Foundation

/// 只读精读工具的本地上下文；索引与读取都限定在续写锚点之前。
public struct MuseRecallToolContext: Sendable {
    public var manuscript: String
    public var continuationAnchor: Int? = nil
    public var losslessHistory: [LLMMessage] = []

    public init(
        manuscript: String,
        continuationAnchor: Int? = nil,
        losslessHistory: [LLMMessage] = []
    ) {
        self.manuscript = manuscript
        self.continuationAnchor = continuationAnchor
        self.losslessHistory = losslessHistory
    }
}

public struct MuseRecallToolExecution: Equatable, Sendable {
    public var callID: String
    public var toolName: String
    public var output: String
    public var newlyDeliveredParagraphs: Set<Int> = []

    public init(
        callID: String,
        toolName: String,
        output: String,
        newlyDeliveredParagraphs: Set<Int> = []
    ) {
        self.callID = callID
        self.toolName = toolName
        self.output = output
        self.newlyDeliveredParagraphs = newlyDeliveredParagraphs
    }
}

public func readCollapseLabel(start: Int, end: Int) -> String {
    start == end
        ? "[P\(start) 已在本轮前文提供，略]"
        : "[P\(start)–P\(end) 已在本轮前文提供，略]"
}

struct ReadBodyResult {
    let text: String
    let included: [ParagraphChunk]
    let newlyDelivered: Set<Int>
}

struct ReadBodyAccumulator {
    private var parts: [String] = []
    private var characterCount = 0
    private var currentChapter: Int? = nil
    private var lastPartWasCollapsed = false
    private var lastCollapsedStart: Int? = nil
    private var lastCollapsedEnd: Int? = nil
    private var lastCollapsedChapter: Int? = nil
    private var lastCollapsedLabel: String? = nil

    var included: [ParagraphChunk] = []
    var newlyDelivered = Set<Int>()

    var text: String { parts.joined(separator: "\n\n") }

    mutating func append(
        _ paragraph: ParagraphChunk,
        chapterTitle: String,
        delivered: Set<Int>,
        includeChapterHeaders: Bool,
        characterBudget: Int
    ) -> Bool {
        let chapterChanged = includeChapterHeaders && currentChapter != paragraph.chapterNumber
        let chapterHeader = chapterChanged
            ? "【第 \(paragraph.chapterNumber) 章 · \(chapterTitle)】"
            : nil

        if delivered.contains(paragraph.paragraphNumber) {
            let extendsCollapse = lastPartWasCollapsed
                && lastCollapsedChapter == paragraph.chapterNumber
                && lastCollapsedEnd == paragraph.paragraphNumber - 1
            if extendsCollapse,
               let start = lastCollapsedStart,
               let oldLabel = lastCollapsedLabel {
                let newLabel = readCollapseLabel(start: start, end: paragraph.paragraphNumber)
                let newCount = characterCount - oldLabel.count + newLabel.count
                guard newCount <= characterBudget else { return false }
                parts[parts.count - 1] = newLabel
                characterCount = newCount
                lastCollapsedEnd = paragraph.paragraphNumber
                lastCollapsedLabel = newLabel
                included.append(paragraph)
                return true
            }

            let label = readCollapseLabel(
                start: paragraph.paragraphNumber,
                end: paragraph.paragraphNumber
            )
            let addition = Self.appendedCharacterCount(
                partsEmpty: parts.isEmpty,
                chapterHeader: chapterHeader,
                block: label
            )
            let newCount = characterCount + addition
            guard newCount <= characterBudget else { return false }
            if let chapterHeader {
                parts.append(chapterHeader)
                currentChapter = paragraph.chapterNumber
            }
            parts.append(label)
            characterCount = newCount
            lastPartWasCollapsed = true
            lastCollapsedStart = paragraph.paragraphNumber
            lastCollapsedEnd = paragraph.paragraphNumber
            lastCollapsedChapter = paragraph.chapterNumber
            lastCollapsedLabel = label
            included.append(paragraph)
            return true
        }

        let block = "[P\(paragraph.paragraphNumber)] \(paragraph.text)"
        let addition = Self.appendedCharacterCount(
            partsEmpty: parts.isEmpty,
            chapterHeader: chapterHeader,
            block: block
        )
        let newCount = characterCount + addition
        guard newCount <= characterBudget else { return false }
        if let chapterHeader {
            parts.append(chapterHeader)
            currentChapter = paragraph.chapterNumber
        }
        parts.append(block)
        characterCount = newCount
        lastPartWasCollapsed = false
        lastCollapsedStart = nil
        lastCollapsedEnd = nil
        lastCollapsedChapter = nil
        lastCollapsedLabel = nil
        included.append(paragraph)
        newlyDelivered.insert(paragraph.paragraphNumber)
        return true
    }

    private static func appendedCharacterCount(
        partsEmpty: Bool,
        chapterHeader: String?,
        block: String
    ) -> Int {
        var addition = partsEmpty ? 0 : 2
        if let chapterHeader {
            addition += chapterHeader.count + 2
        }
        return addition + block.count
    }
}

/// 只读工具契约与本地执行器：正文检索、正文精读与折叠对话恢复均无副作用。
public enum MuseRecallTools {
    public static let maxStepsPerTurn = 6
    public static let maxOutputCharacters = 8_000
    public static let defaultSearchHits = 8
    public static let expandedSearchHits = 16
    public static let defaultReadBefore = 3
    public static let defaultReadAfter = 6

    public static let finalRoundConstraint = "\n\n[系统提示：本轮检索步数已达上限，请直接基于以上已读取的完整原文回答，不要再调用任何工具。]"

    public static let searchManuscriptName = "search_manuscript"
    public static let readManuscriptName = "read_manuscript"
    public static let restoreTurnName = "restore_turn"

    public static let definitions: [LLMToolDefinition] = [
        LLMToolDefinition(
            name: searchManuscriptName,
            description: "精确优先检索续写锚点之前的正文。默认精确字面子串匹配；空格分隔多词要求同段同时命中全部词；regex=true 时按正则表达式匹配。限定 chapter 精确零命中会自动扩大至全书；全书精确仍零命中时自动降级为段落级 BM25F（标题权重 3.0、正文权重 1.0）与短语词法检索。默认最多返回 8 条，expand=true 展开至 16 条，超限按全书进度分桶抽样并返回总命中数与按章分布。",
            parametersJSON: """
            {"type":"object","properties":{"query":{"type":"string","description":"精确字面、空格分隔多词或正则表达式"},"regex":{"type":"boolean","description":"是否按正则表达式匹配，默认 false"},"case_sensitive":{"type":"boolean","description":"是否区分大小写，默认 false"},"chapter":{"type":"integer","description":"可选，1-based 章号，限定单章检索"},"expand":{"type":"boolean","description":"是否将返回上限从 8 条展开至 16 条，默认 false"}},"required":["query"]}
            """
        ),
        LLMToolDefinition(
            name: readManuscriptName,
            description: "连续精读续写锚点之前的完整原文。传入 paragraph（1-based 全局段号）时以该段为中心读取，默认 before=3、after=6；未传 paragraph 而传 chapter（1-based 章号）时从章首或 start_paragraph 开始连续读取，可受 max_paragraphs 与 8,000 字上限约束。每段带 [P段号] 前缀，只按整段边界截断，自动标注跨章边界；已在本轮前文展示的段落折叠为单行提示，不重复输出。",
            parametersJSON: """
            {"type":"object","properties":{"paragraph":{"type":"integer","description":"1-based 全局段号；提供时围绕该段读取"},"before":{"type":"integer","description":"围绕 paragraph 时向前读取段数，默认 3"},"after":{"type":"integer","description":"围绕 paragraph 时向后读取段数，默认 6"},"chapter":{"type":"integer","description":"1-based 章号；未提供 paragraph 时按章读取"},"start_paragraph":{"type":"integer","description":"按章读取时的 1-based 全局起始段号；省略则从章首开始"},"max_paragraphs":{"type":"integer","description":"按章读取时最多读取段数；省略则读至章末或 8,000 字上限"}},"required":[]}
            """
        ),
        LLMToolDefinition(
            name: restoreTurnName,
            description: "从无损历史中恢复已被 ReFold 折叠的早期对话步骤原文。仅在需要核对早期具体指令、回复或废弃草稿时调用；结果直接追加于上下文末尾，不改变前部折叠边界。",
            parametersJSON: """
            {"type":"object","properties":{"step_range":{"type":"string","description":"步骤序号或闭区间，例如 2 或 1-3"}},"required":["step_range"]}
            """
        ),
    ]

    public static func supportsNativeTools(provider: ProviderSetting?) -> Bool {
        guard let provider else { return false }
        return !provider.disablesNativeTools
    }

    public static func execute(
        call: LLMToolCall,
        context: MuseRecallToolContext,
        index: ManuscriptRecallIndex? = nil,
        deliveredParagraphs: Set<Int> = []
    ) -> MuseRecallToolExecution {
        let args = parseArguments(call.arguments)
        let result: ToolResult

        switch call.functionName {
        case searchManuscriptName:
            let resolvedIndex = resolveIndex(provided: index, context: context)
            result = executeSearch(
                query: stringArgument(args, keys: ["query", "pattern", "keyword", "q"]),
                useRegex: boolArgument(args, keys: ["regex", "use_regex"]) ?? false,
                caseSensitive: boolArgument(args, keys: ["case_sensitive", "caseSensitive"]) ?? false,
                chapter: intArgument(args, keys: ["chapter", "chapter_index", "chapterIndex"]),
                expand: boolArgument(args, keys: ["expand"]) ?? false,
                delivered: deliveredParagraphs,
                index: resolvedIndex
            )
        case readManuscriptName:
            let resolvedIndex = resolveIndex(provided: index, context: context)
            result = executeRead(
                paragraph: intArgument(args, keys: ["paragraph", "paragraph_number", "paragraphIndex"]),
                before: intArgument(args, keys: ["before", "before_count"]),
                after: intArgument(args, keys: ["after", "after_count"]),
                chapter: intArgument(args, keys: ["chapter", "chapter_index", "chapterIndex"]),
                startParagraph: intArgument(args, keys: ["start_paragraph", "start", "from_paragraph"]),
                maxParagraphs: intArgument(args, keys: ["max_paragraphs", "max", "limit"]),
                delivered: deliveredParagraphs,
                index: resolvedIndex
            )
        case restoreTurnName:
            let stepRange = stringArgument(
                args,
                keys: ["step_range", "stepRange", "range", "turn"]
            )
            result = ToolResult(
                output: ReFoldManager.restoreTurns(
                    stepRange: stepRange,
                    from: context.losslessHistory
                )
            )
        default:
            result = ToolResult(
                output: "未知只读工具：\(call.functionName)。可用工具只有：\(searchManuscriptName)、\(readManuscriptName)、\(restoreTurnName)。"
            )
        }

        return MuseRecallToolExecution(
            callID: call.id,
            toolName: call.functionName,
            output: result.output,
            newlyDeliveredParagraphs: result.newlyDeliveredParagraphs
        )
    }

    struct ToolResult {
        let output: String
        var newlyDeliveredParagraphs: Set<Int> = []
    }

    private static func resolveIndex(
        provided: ManuscriptRecallIndex?,
        context: MuseRecallToolContext
    ) -> ManuscriptRecallIndex {
        if let provided {
            if let anchor = context.continuationAnchor {
                let clamped = max(0, min(anchor, (context.manuscript as NSString).length))
                if provided.effectiveUTF16Length <= clamped {
                    return provided
                }
            } else {
                return provided
            }
        }
        return ManuscriptRecallIndex(
            manuscript: context.manuscript,
            continuationAnchor: context.continuationAnchor
        )
    }

    // MARK: - 参数与文本边界

    private static func parseArguments(_ raw: String) -> JSONValue? {
        JSONValue.parse(raw)
    }

    private static func stringArgument(_ args: JSONValue?, keys: [String]) -> String {
        for key in keys {
            guard let raw = args?[key]?.stringValue else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }

    private static func intArgument(_ args: JSONValue?, keys: [String]) -> Int? {
        for key in keys {
            guard let value = args?[key] else { continue }
            if let intValue = value.intValue { return intValue }
            if let doubleValue = value.doubleValue,
               doubleValue.isFinite,
               doubleValue >= Double(Int.min),
               doubleValue < Double(Int.max) {
                return Int(doubleValue)
            }
            if let text = value.stringValue,
               let intValue = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return intValue
            }
        }
        return nil
    }

    private static func boolArgument(_ args: JSONValue?, keys: [String]) -> Bool? {
        for key in keys {
            guard let value = args?[key] else { continue }
            if let boolValue = value.boolValue { return boolValue }
            guard let text = value.stringValue else { continue }
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "是":
                return true
            case "false", "0", "no", "否":
                return false
            default:
                continue
            }
        }
        return nil
    }

    static func boundedOutput(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let lineNotice = "\n…（结果已按完整行截断）"
        let hardNotice = "\n…（结果已截断）"
        let prefix = String(text.prefix(max(0, maxChars - lineNotice.count)))
        if let lineBreak = prefix.range(of: "\n", options: .backwards),
           prefix.distance(from: prefix.startIndex, to: lineBreak.lowerBound)
            >= (maxChars - lineNotice.count) * 7 / 10 {
            return String(prefix[..<lineBreak.lowerBound]) + lineNotice
        }
        return String(text.prefix(max(0, maxChars - hardNotice.count))) + hardNotice
    }
}
