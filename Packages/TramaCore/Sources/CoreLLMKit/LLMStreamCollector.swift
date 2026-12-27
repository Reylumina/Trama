// LLM 流式消费状态机：负责原始行日志、思考标签拆分、用量统计与结束校验。

import CoreContextKit
import CoreModelKit
import Foundation

public struct LLMStreamCollector {
    private static let rawLogLimit = 40

    private var splitter: ThinkTagStreamSplitter
    private let useThinkTagSplitter: Bool
    private(set) var rawLog: [String] = []
    private(set) var undecodableLines = 0
    private(set) var emittedAnything = false
    var finishReason: String?
    var sawDone = false

    private(set) var accumulatedOutput = ""
    private(set) var accumulatedReasoning = ""
    private(set) var emittedToolCalls: [LLMToolCall] = []

    private(set) var reportedPromptTokens = 0
    private(set) var reportedCachedTokens = 0
    private(set) var reportedCompletionTokens = 0
    private(set) var reportedTotalTokens = 0

    init(useThinkTagSplitter: Bool = true) {
        self.useThinkTagSplitter = useThinkTagSplitter
        self.splitter = ThinkTagStreamSplitter()
    }

    mutating func recordRawLine(_ line: String) {
        guard rawLog.count < Self.rawLogLimit, !line.isEmpty else { return }
        rawLog.append(line)
    }

    mutating func noteUndecodableLine() {
        undecodableLines += 1
    }

    mutating func noteEmitted() {
        emittedAnything = true
    }

    mutating func emitProse(
        _ text: String,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) {
        guard !text.isEmpty else { return }
        if useThinkTagSplitter {
            yieldSplitEvents(splitter.push(text), continuation: continuation)
        } else {
            emittedAnything = true
            accumulatedOutput += text
            continuation.yield(.delta(text))
        }
    }

    mutating func emitReasoning(
        _ text: String,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) {
        guard !text.isEmpty else { return }
        emittedAnything = true
        accumulatedReasoning += text
        continuation.yield(.reasoning(text))
    }

    mutating func emitReasoningSignature(
        _ signature: String,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) {
        guard !signature.isEmpty else { return }
        emittedAnything = true
        continuation.yield(.reasoningSignature(signature))
    }

    mutating func emitToolCalls(
        _ calls: [LLMToolCall],
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) {
        guard !calls.isEmpty else { return }
        emittedAnything = true
        emittedToolCalls.append(contentsOf: calls)
        continuation.yield(.toolCalls(calls))
    }

    mutating func noteUsage(
        prompt: Int? = nil,
        completion: Int? = nil,
        total: Int? = nil,
        cached: Int? = nil,
        useMaxForPrompt: Bool = false,
        useMaxForCompletion: Bool = false
    ) {
        if let prompt, prompt > 0 {
            reportedPromptTokens = useMaxForPrompt ? max(reportedPromptTokens, prompt) : prompt
        }
        if let cached, cached > 0 {
            reportedCachedTokens = max(reportedCachedTokens, cached)
        }
        if let completion, completion > 0 {
            reportedCompletionTokens = useMaxForCompletion
                ? max(reportedCompletionTokens, completion)
                : completion
        }
        if let total, total > 0 {
            reportedTotalTokens = total
        }
    }

    /// 统一上报缓存命中观测与 token 用量，供各客户端流式 `defer` 调用。
    func reportUsageIfNeeded(
        providerKind: String,
        request: LLMRequest,
        pendingToolCalls: [LLMToolCall] = [],
        onUsage: (@Sendable (LLMUsageRecord) -> Void)?
    ) {
        if reportedPromptTokens > 0 || reportedCachedTokens > 0 {
            LLMTokenUsage.recordCacheObservation(
                provider: providerKind,
                promptTokens: reportedPromptTokens,
                cachedTokens: reportedCachedTokens
            )
        }
        let toolCalls = emittedToolCalls.isEmpty ? pendingToolCalls : emittedToolCalls
        let hasPayload = emittedAnything
            || reportedTotalTokens > 0
            || reportedPromptTokens > 0
            || reportedCompletionTokens > 0
        let record = LLMTokenUsage.resolveRecord(
            reportedPrompt: reportedPromptTokens,
            reportedCompletion: reportedCompletionTokens,
            reportedTotal: reportedTotalTokens > 0 ? reportedTotalTokens : nil,
            reportedCached: reportedCachedTokens,
            request: request,
            outputText: accumulatedOutput,
            reasoningText: accumulatedReasoning,
            toolCalls: toolCalls,
            emittedAnything: hasPayload
        )
        if record.totalTokens > 0 {
            onUsage?(record)
        }
    }

    /// 收尾流式消费：冲刷残留标签缓存、下发工具调用、校验截断/损坏/空响应并结束流。
    mutating func finishStream(
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation,
        pendingToolCalls: [LLMToolCall] = [],
        requireDoneOrReasonOnUndecodable: Bool = true,
        emptyDetailFallback: String = "（连接建立但没有收到任何 SSE 行）",
        failOnTruncatedReason: String? = nil,
        truncatedMessage: String? = nil
    ) throws {
        if useThinkTagSplitter {
            yieldSplitEvents(splitter.finish(), continuation: continuation)
        }
        emitToolCalls(pendingToolCalls, continuation: continuation)

        if let failOnTruncatedReason, finishReason == failOnTruncatedReason {
            throw LLMError.truncated(
                detail: truncatedMessage ?? "finish_reason=\(failOnTruncatedReason)"
            )
        }

        let missingEndMarker = finishReason == nil && (!requireDoneOrReasonOnUndecodable || !sawDone)
        if emittedAnything, undecodableLines > 0, missingEndMarker {
            throw LLMError.streamError(
                detail: "流中有 \(undecodableLines) 行无法解析，且未收到结束标记；本次回复可能不完整。"
            )
        }

        if !emittedAnything {
            let detail = rawLog.joined(separator: " / ")
            continuation.finish(
                throwing: LLMError.emptyResponse(
                    detail: detail.isEmpty ? emptyDetailFallback : detail
                )
            )
            return
        }

        continuation.yield(.finished(reason: finishReason))
        continuation.finish()
    }

    private mutating func yieldSplitEvents(
        _ events: [LLMStreamEvent],
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) {
        for event in events {
            emittedAnything = true
            switch event {
            case .delta(let delta):
                accumulatedOutput += delta
            case .reasoning(let delta):
                accumulatedReasoning += delta
            case .reasoningSignature, .toolCalls, .finished:
                break
            }
            continuation.yield(event)
        }
    }
}
