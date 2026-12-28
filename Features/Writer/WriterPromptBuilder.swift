// 写作台请求组装：将值类型快照转换为发送给模型的消息序列。
//
// 基于不可变快照在后台组装提示词，不阻塞主线程。

import CoreTextKit
import CoreContextKit
import CoreModelKit
import Foundation
import CoreNarrativeKit

/// 一次写作请求的动作。
enum WriterPromptAction: Equatable {
    case send(instruction: String)
    case continueWriting
    case regenerate(beforeIndex: Int)
}

/// 组装一次请求所需的全部输入。全部是值类型，可安全跨线程。
struct WriterPromptSnapshot {
    var action: WriterPromptAction
    var manuscript: String
    var messages: [ChatMessage]
    var settings: AppSettings
    var projectID: String
    var enabledUniverseEntryIDs: [String]
    var bodyPromptSendWhole: Bool
    var bodyPromptTailCodePoints: Int
    var continuationAnchor: Int?
    /// 本场正文起始位置（UTF-16 偏移）；非 nil 时仅将本场起点之后的正文放入活跃正文窗口。
    var sceneBoundaryOffset: Int? = nil
    /// 调用方显式指定的正文范围（预算重试的末尾片段）；`.full` 表示按设置推导。
    var explicitBodyRange: PromptLibrary.BodyRange
    /// 历史裁剪与预算检查共用的有效输入预算。
    var inputBudget: Int
    /// 叙事状态，用于三层缓存上下文装配。
    var narrativeState: NarrativeState? = nil
    /// 显式覆写只读工具开关；nil 时依据当前服务商协议自动决定。
    var enableReadOnlyTools: Bool? = nil
    /// 增量分页 BM25 索引快照，供无工具通道复用按页缓存检索。
    var bm25Index: ManuscriptIndex.IncrementalBM25Index? = nil
}

struct WriterPreparedPrompt {
    var messages: [LLMMessage]
    var sourceIds: [String]
    var omittedHistoryMessages: Int
    var estimatedInputTokens: Int
    var tools: [LLMToolDefinition] = []
    var updatedReFoldBoundary: ReFoldBoundary? = nil
    /// 与 `ReFoldManager` 折叠序号对齐的历史快照，供 `restore_turn` 查阅。
    var toolHistory: [LLMMessage] = []
    var ephemeralTailInstruction: String? = nil
    var promptCacheKey: String? = nil
    var hasContinuationTailTuple: Bool = false
}

/// 预算重试的三种结果。
enum WriterPromptRetryResult {
    case prepared(WriterPreparedPrompt)
    /// 正文已裁剪至最小仍超出预算。
    case cannotTrim
    /// 裁剪至末尾后仍超出预算。
    case stillTooLarge(characters: Int)
}

enum WriterPromptBuilder {

    /// 单次组装纯函数，不访问会话与磁盘；各耗时阶段前通过 `Task.checkCancellation()` 响应取消。
    static func prepare(_ snapshot: WriterPromptSnapshot) throws -> WriterPreparedPrompt {
        try build(snapshot)
    }

    /// 组装本体，阶段间执行任务取消检查。
    private static func build(_ snapshot: WriterPromptSnapshot) throws -> WriterPreparedPrompt {
        try Task.checkCancellation()
        let workspace = snapshot.narrativeState ?? NarrativeState()
        return try buildWithNarrativeOrchestrator(
            snapshot,
            workspace: workspace
        )
    }

    private static func resolvedTailCodePointOverride(for snapshot: WriterPromptSnapshot) -> Int? {
        if case .tail(let explicitCount) = snapshot.explicitBodyRange {
            return max(256, explicitCount)
        }
        if snapshot.bodyPromptSendWhole {
            return max(1, snapshot.manuscript.unicodeScalars.count)
        }
        if snapshot.bodyPromptTailCodePoints > 0 {
            return max(256, snapshot.bodyPromptTailCodePoints)
        }
        return nil
    }

    private static func buildWithNarrativeOrchestrator(
        _ snapshot: WriterPromptSnapshot,
        workspace: NarrativeState
    ) throws -> WriterPreparedPrompt {
        try Task.checkCancellation()
        let reasoningPolicy = snapshot.settings.reasoningContextPolicy
        let tailTier: ManuscriptTailTier = snapshot.bodyPromptSendWhole
            ? .long
            : ManuscriptTailTier.from(codePoints: snapshot.bodyPromptTailCodePoints)
        let tailCodePointOverride = resolvedTailCodePointOverride(for: snapshot)
        let enableTools = snapshot.enableReadOnlyTools
            ?? (snapshot.settings.enableWriterReadOnlyTools
                && NarrativeReadTools.supportsNativeTools(provider: snapshot.settings.activeProvider))
        let usesResponsesAPI = snapshot.settings.activeProvider?.kind == .openAICompatible
            && snapshot.settings.activeProvider?.effectiveWireProtocol == .responses

        var history: [LLMMessage]
        let userInstruction: String?
        var continuationFragment: String?

        switch snapshot.action {
        case .send(let instruction):
            history = PromptComposer.llmMessages(
                from: snapshot.messages,
                reasoningPolicy: reasoningPolicy
            )
            userInstruction = instruction
        case .continueWriting:
            if let last = snapshot.messages.last,
               last.role == .assistant,
               last.contextMode == .normal {
                history = PromptComposer.llmMessages(
                    from: snapshot.messages.dropLast(),
                    reasoningPolicy: reasoningPolicy
                )
                continuationFragment = last.content
                userInstruction = nil
            } else {
                history = PromptComposer.llmMessages(
                    from: snapshot.messages,
                    reasoningPolicy: reasoningPolicy
                )
                userInstruction = PromptLibrary.continueLatestBubbleInstruction
            }
        case .regenerate(let index):
            let prefix = index > 0
                ? Array(snapshot.messages[..<min(index, snapshot.messages.count)])
                : []
            var regenHistory = PromptComposer.llmMessages(
                from: prefix,
                reasoningPolicy: reasoningPolicy
            )
            var extractedInstruction: String?
            if let last = regenHistory.last, last.role == .assistant {
                regenHistory.removeLast()
                continuationFragment = last.content
            } else if let last = regenHistory.last, last.role == .user {
                regenHistory.removeLast()
                extractedInstruction = last.content
            }
            history = regenHistory
            userInstruction = extractedInstruction
        }

        try Task.checkCancellation()
        let orchestrated = ContextOrchestrator.compose(
            workspace: workspace,
            manuscript: snapshot.manuscript,
            history: history,
            userInstruction: userInstruction,
            settings: snapshot.settings,
            enabledUniverseEntryIDs: snapshot.enabledUniverseEntryIDs,
            continuationAnchor: snapshot.continuationAnchor,
            sceneBoundaryOffset: snapshot.sceneBoundaryOffset,
            tailTier: tailTier,
            tailCodePointLimitOverride: tailCodePointOverride,
            inputBudget: snapshot.inputBudget,
            enableTools: enableTools,
            povCharacterID: workspace.activePOVCharacterID,
            bm25Index: snapshot.bm25Index,
            useOutOfBandTailInstruction: usesResponsesAPI
        )
        try Task.checkCancellation()

        var finalMessages = orchestrated.messages
        var hasContinuationTailTuple = false
        if let fragment = continuationFragment, !fragment.isEmpty {
            finalMessages.append(.assistant(UTF16Boundary.codePointTail(fragment, limit: 2_000)))
            finalMessages.append(.user(PromptLibrary.continueLastFragmentInstruction))
            hasContinuationTailTuple = true
        }

        var sourceIDs = ["narrative:frozen-prefix", "narrative:query-cone"]
        if !snapshot.settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceIDs.append("preset:global")
        }
        if orchestrated.didInjectTailPresetAnchor {
            sourceIDs.append("narrative:tail-preset-anchor")
        }
        if orchestrated.usedFallbackBM25 {
            sourceIDs.append("narrative:fallback-bm25")
        }
        let promptCacheKey = "trama-\(snapshot.projectID)-\(PromptComposer.shortHash(orchestrated.frozenSystemPrefix))"
        return WriterPreparedPrompt(
            messages: finalMessages,
            sourceIds: sourceIDs,
            omittedHistoryMessages: orchestrated.foldedTurnCount,
            estimatedInputTokens: TokenEstimator.estimate(messages: finalMessages),
            tools: orchestrated.tools,
            updatedReFoldBoundary: orchestrated.updatedReFoldBoundary,
            toolHistory: orchestrated.tools.isEmpty ? [] : history,
            ephemeralTailInstruction: orchestrated.ephemeralTailInstruction,
            promptCacheKey: promptCacheKey,
            hasContinuationTailTuple: hasContinuationTailTuple
        )
    }

    /// 预算超限时裁剪正文尾部并重新组装，支持异步取消。
    static func retryAfterTrimming(_ snapshot: WriterPromptSnapshot) throws -> WriterPromptRetryResult {
        try Task.checkCancellation()
        var full = snapshot
        full.explicitBodyRange = .full
        let preparedFull = try prepare(full)
        try Task.checkCancellation()
        if preparedFull.estimatedInputTokens <= snapshot.inputBudget {
            return .prepared(preparedFull)
        }

        // 预算基数基于实际待发送正文片段计算，避免全量正文干扰裁剪口径。
        let tailTier: ManuscriptTailTier = snapshot.bodyPromptSendWhole
            ? .long
            : ManuscriptTailTier.from(codePoints: snapshot.bodyPromptTailCodePoints)
        let overrideCount = resolvedTailCodePointOverride(for: snapshot)
        let baselineTailText = ContextOrchestrator.effectiveTailText(
            manuscript: snapshot.manuscript,
            continuationAnchor: snapshot.continuationAnchor,
            sceneBoundaryOffset: snapshot.sceneBoundaryOffset,
            tailTier: tailTier,
            tailCodePointLimitOverride: overrideCount
        ).tailText

        let excess = preparedFull.estimatedInputTokens - snapshot.inputBudget
        var manuscriptBudget = max(
            256,
            TokenEstimator.estimate(baselineTailText) - max(excess, 0)
        )
        var trimmed = try WriterBudgeting.trimTail(
            baselineTailText,
            toTokens: manuscriptBudget
        )
        try Task.checkCancellation()
        guard !trimmed.isEmpty, trimmed != baselineTailText else {
            return .cannotTrim
        }

        var next = snapshot
        for _ in 0..<4 {
            // 保留原始正文、锚点与换场边界，仅用 `explicitBodyRange` 收缩尾部窗口，防止重试时剧透。
            next.explicitBodyRange = .tail(count: trimmed.unicodeScalars.count)
            let prepared = try prepare(next)
            try Task.checkCancellation()
            if prepared.estimatedInputTokens <= snapshot.inputBudget {
                return .prepared(prepared)
            }
            let over = prepared.estimatedInputTokens - snapshot.inputBudget
            let reducedBudget = manuscriptBudget - max(32, over + 16)
            guard reducedBudget >= 64 else {
                return .stillTooLarge(characters: trimmed.count)
            }
            manuscriptBudget = reducedBudget
            trimmed = try WriterBudgeting.trimTail(baselineTailText, toTokens: manuscriptBudget)
            try Task.checkCancellation()
            guard !trimmed.isEmpty else {
                return .stillTooLarge(characters: 0)
            }
        }
        return .stillTooLarge(characters: trimmed.count)
    }
}

/// 将正文裁剪至 token 预算内，保留末尾部分。
enum WriterBudgeting {
    static func trimTail(_ text: String, toTokens budget: Int) throws -> String {
        try Task.checkCancellation()
        return TokenEstimator.trimTail(text, toTokens: budget)
    }
}
