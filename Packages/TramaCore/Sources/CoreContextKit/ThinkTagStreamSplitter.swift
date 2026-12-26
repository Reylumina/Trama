import CoreModelKit
import Foundation

/// 流式 `<think>...</think>` 标签剥离状态机：按标签边界自动拆分为 `.reasoning` 与 `.delta`，支持标签被 SSE 分片截断。
public struct ThinkTagStreamSplitter: Sendable {
    private static let openTag = "<think>"
    private static let closeTag = "</think>"

    private var insideThink: Bool
    private var buffer: String = ""
    private var trimLeadingNewlineAfterClose: Bool = false
    private var checkDuplicateOpenTag: Bool

    public init(startsInsideThink: Bool = false) {
        self.insideThink = startsInsideThink
        self.checkDuplicateOpenTag = startsInsideThink
    }

    public mutating func push(_ chunk: String) -> [LLMStreamEvent] {
        guard !chunk.isEmpty else { return [] }
        buffer += chunk
        var events: [LLMStreamEvent] = []

        while !buffer.isEmpty {
            if !consumePostCloseNewlineIfNeeded() { break }
            if buffer.isEmpty { break }
            if insideThink && !consumeDuplicateOpenTagIfNeeded() { break }
            if buffer.isEmpty { break }

            let targetTag = insideThink ? Self.closeTag : Self.openTag
            guard emitUntilTag(targetTag, asReasoning: insideThink, into: &events) else { break }
            let closedThink = insideThink
            insideThink.toggle()
            if closedThink {
                trimLeadingNewlineAfterClose = true
            }
        }
        return events
    }

    private mutating func consumePostCloseNewlineIfNeeded() -> Bool {
        guard trimLeadingNewlineAfterClose else { return true }
        if buffer == "\r" { return false }
        if buffer.hasPrefix("\r\n") || buffer.hasPrefix("\n") {
            buffer.removeFirst(1)
        }
        trimLeadingNewlineAfterClose = false
        return true
    }

    private mutating func consumeDuplicateOpenTagIfNeeded() -> Bool {
        guard checkDuplicateOpenTag else { return true }
        if buffer.count < Self.openTag.count && Self.openTag.hasPrefix(buffer) {
            return false
        }
        if buffer.hasPrefix(Self.openTag) {
            buffer.removeFirst(Self.openTag.count)
            if buffer.hasPrefix("\r\n") || buffer.hasPrefix("\n") {
                buffer.removeFirst(1)
            }
        }
        checkDuplicateOpenTag = false
        return true
    }

    private mutating func emitUntilTag(
        _ tag: String,
        asReasoning: Bool,
        into events: inout [LLMStreamEvent]
    ) -> Bool {
        if let range = buffer.range(of: tag) {
            let segment = String(buffer[..<range.lowerBound])
            if !segment.isEmpty {
                events.append(asReasoning ? .reasoning(segment) : .delta(segment))
            }
            buffer.removeSubrange(..<range.upperBound)
            return true
        }
        let keep = Self.trailingPartialPrefixLength(of: tag, in: buffer)
        let emitCount = buffer.count - keep
        if emitCount > 0 {
            let cut = buffer.index(buffer.startIndex, offsetBy: emitCount)
            let segment = String(buffer[..<cut])
            events.append(asReasoning ? .reasoning(segment) : .delta(segment))
            buffer.removeSubrange(..<cut)
        }
        return false
    }

    public mutating func finish() -> [LLMStreamEvent] {
        guard !buffer.isEmpty else { return [] }
        let tail = buffer
        buffer = ""
        trimLeadingNewlineAfterClose = false
        return [insideThink ? .reasoning(tail) : .delta(tail)]
    }

    /// 一次性文本（非流式 `complete`）剥离 `<think>...</think>`。
    public static func stripThinkTags(
        from text: String,
        startsInsideThink: Bool = false
    ) -> (prose: String, reasoning: String) {
        var splitter = ThinkTagStreamSplitter(startsInsideThink: startsInsideThink)
        let events = splitter.push(text) + splitter.finish()
        var prose = ""
        var reasoning = ""
        for event in events {
            switch event {
            case .delta(let chunk):
                prose += chunk
            case .reasoning(let chunk):
                reasoning += chunk
            case .toolCalls, .finished:
                break
            }
        }
        var trimmedReasoning = reasoning
        while trimmedReasoning.hasPrefix("\r\n") || trimmedReasoning.hasPrefix("\n") {
            trimmedReasoning.removeFirst(1)
        }
        return (prose, trimmedReasoning)
    }

    private static func trailingPartialPrefixLength(of tag: String, in text: String) -> Int {
        let maxLen = min(tag.count - 1, text.count)
        guard maxLen > 0 else { return 0 }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if text.hasSuffix(tag.prefix(len)) {
                return len
            }
        }
        return 0
    }
}
