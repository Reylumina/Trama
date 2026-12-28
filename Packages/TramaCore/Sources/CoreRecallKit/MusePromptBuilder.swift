import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 一次灵感请求的动作。
public enum MusePromptAction: Equatable, Sendable {
    case send(instruction: String)
    case continueWriting
    case regenerate(beforeIndex: Int)
}

/// 双模式正文召回请求快照；除可选的线程安全索引缓存外均为值类型，可跨线程组装。
public struct MusePromptSnapshot: Sendable {
    public var action: MusePromptAction
    public var manuscript: String
    public var messages: [ChatMessage]
    public var config: MusePromptConfig
    public var projectID: String
    public var bodyPromptSendWhole: Bool
    public var bodyPromptTailCodePoints: Int
    public var continuationAnchor: Int?
    public var explicitBodyRange: PromptBodyRange
    public var inputBudget: Int
    public var enableReadOnlyTools: Bool?
    public var streamingEnabled: Bool
    public var reFoldBoundary: ReFoldBoundary
    public var recallIndexCache: RecallIndexCache?

    public init(
        action: MusePromptAction,
        manuscript: String,
        messages: [ChatMessage],
        config: MusePromptConfig,
        projectID: String,
        bodyPromptSendWhole: Bool,
        bodyPromptTailCodePoints: Int,
        continuationAnchor: Int?,
        explicitBodyRange: PromptBodyRange = .full,
        inputBudget: Int,
        enableReadOnlyTools: Bool? = nil,
        streamingEnabled: Bool = true,
        reFoldBoundary: ReFoldBoundary = ReFoldBoundary(),
        recallIndexCache: RecallIndexCache? = nil
    ) {
        self.action = action
        self.manuscript = manuscript
        self.messages = messages
        self.config = config
        self.projectID = projectID
        self.bodyPromptSendWhole = bodyPromptSendWhole
        self.bodyPromptTailCodePoints = bodyPromptTailCodePoints
        self.continuationAnchor = continuationAnchor
        self.explicitBodyRange = explicitBodyRange
        self.inputBudget = inputBudget
        self.enableReadOnlyTools = enableReadOnlyTools
        self.streamingEnabled = streamingEnabled
        self.reFoldBoundary = reFoldBoundary
        self.recallIndexCache = recallIndexCache
    }
}

public enum MusePromptMode: String, Equatable, Sendable {
    case wholeManuscript
    case longTool
    case longFallback
}

public struct MusePreparedPrompt: Sendable {
    public var messages: [LLMMessage]
    public var sourceIds: [String]
    public var omittedHistoryMessages: Int
    public var estimatedInputTokens: Int
    public var tools: [LLMToolDefinition] = []
    public var updatedReFoldBoundary: ReFoldBoundary? = nil
    public var toolHistory: [LLMMessage] = []
    public var ephemeralTailInstruction: String? = nil
    public var promptCacheKey: String? = nil
    public var hasContinuationTailTuple: Bool = false
    public var mode: MusePromptMode = .wholeManuscript
    public var toolManuscript: String = ""
    public var toolCausalLimit: Int? = nil
    public var toolIndex: ManuscriptRecallIndex? = nil
    public var frozenSystemPrefix: String = ""
    public var recallBudgetTokens: Int = 0
    public var recallPassageCount: Int = 0
    public var deliveredParagraphNumbers: Set<Int> = []
}

public enum MusePromptRetryResult: Sendable {
    case prepared(MusePreparedPrompt)
    case cannotTrim
    case stillTooLarge(characters: Int)
}

/// 灵感提示词装配器：静态 System 前缀保持稳定，正文按短文全量或长文双模式召回装配。
public enum MusePromptBuilder {

    private static let toolRecallCapTokens = 3_200
    private static let fallbackRecallCapTokens = 12_000

    // MARK: - 入口

    public static func prepare(_ snapshot: MusePromptSnapshot) -> MusePreparedPrompt {
        build(snapshot, checkpoint: {})
    }

    public static func prepareCancellable(_ snapshot: MusePromptSnapshot) throws -> MusePreparedPrompt {
        try build(snapshot) {
            try Task.checkCancellation()
        }
    }

    private struct ActionContext {
        let history: [LLMMessage]
        let userInstruction: String?
        let continuationFragment: String?
    }

    private struct WorkspaceAssembly {
        let text: String
        let sourceIds: [String]
        let tools: [LLMToolDefinition]
        let toolIndex: ManuscriptRecallIndex?
        let recallBudgetTokens: Int
        let recallPassageCount: Int
        let deliveredParagraphNumbers: Set<Int>
    }

    private static func build(
        _ snapshot: MusePromptSnapshot,
        checkpoint: () throws -> Void
    ) rethrows -> MusePreparedPrompt {
        try checkpoint()
        let budget = max(1, snapshot.inputBudget)
        let actionContext = extractActionContext(
            from: snapshot,
            reasoningPolicy: snapshot.config.reasoningContextPolicy
        )
        try checkpoint()

        let staticPrefix = staticSystemPrefix(config: snapshot.config)
        let cleanInstruction = actionContext.userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usesResponsesAPI = snapshot.config.usesResponsesAPI
        let tailAnchorRaw = tailPresetAnchor(config: snapshot.config)
        let ephemeralTailInstruction = usesResponsesAPI ? tailAnchorRaw : nil
        let inlineTailAnchor = usesResponsesAPI ? nil : tailAnchorRaw
        try checkpoint()

        let causalPrefix = ManuscriptRecallIndex.causalPrefix(
            of: snapshot.manuscript,
            before: snapshot.continuationAnchor
        )
        let rawTailLimit = max(256, snapshot.bodyPromptTailCodePoints)
        let rawTail = UTF16Boundary.codePointTail(causalPrefix, limit: rawTailLimit)
        let explicitTail = resolveExplicitTail(
            for: snapshot.explicitBodyRange,
            causalPrefix: causalPrefix
        )
        let toolsRequested = snapshot.enableReadOnlyTools ?? snapshot.config.enableRecallTools
        let enableTools = toolsRequested && snapshot.config.providerSupportsTools && snapshot.streamingEnabled
        let mode = resolvePromptMode(
            snapshot: snapshot,
            causalPrefix: causalPrefix,
            rawTailLimit: rawTailLimit,
            explicitTail: explicitTail,
            enableTools: enableTools
        )
        try checkpoint()

        let workspace: WorkspaceAssembly
        if mode == .wholeManuscript {
            workspace = buildWholeManuscriptWorkspace(
                causalPrefix: causalPrefix,
                explicitTail: explicitTail,
                continuationAnchor: snapshot.continuationAnchor,
                inlineTailAnchor: inlineTailAnchor
            )
        } else {
            workspace = buildRecallWorkspace(
                snapshot: snapshot,
                causalPrefix: causalPrefix,
                rawTail: rawTail,
                staticPrefix: staticPrefix,
                cleanInstruction: cleanInstruction,
                continuationFragment: actionContext.continuationFragment,
                inlineTailAnchor: inlineTailAnchor,
                ephemeralTailInstruction: ephemeralTailInstruction,
                enableTools: enableTools,
                budget: budget
            )
        }
        try checkpoint()

        let trimmedFragment = actionContext.continuationFragment.map {
            UTF16Boundary.codePointTail($0, limit: 2_000)
        }
        let fragmentMessages: [LLMMessage] = (trimmedFragment?.isEmpty ?? true)
            ? []
            : [
                .assistant(trimmedFragment ?? ""),
                .user(MusePromptLibrary.continueLastFragmentInstruction),
            ]

        var fixedMessages: [LLMMessage] = []
        if !staticPrefix.isEmpty { fixedMessages.append(.system(staticPrefix)) }
        if !workspace.text.isEmpty { fixedMessages.append(.user(workspace.text)) }
        if !cleanInstruction.isEmpty { fixedMessages.append(.user(cleanInstruction)) }
        fixedMessages.append(contentsOf: fragmentMessages)
        let fixedTokens = TokenEstimator.estimate(messages: fixedMessages)
            + (ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)
        let remainingForHistory = max(0, budget - fixedTokens)

        let reFoldPlan = ReFoldManager.apply(
            history: actionContext.history,
            boundary: snapshot.reFoldBoundary,
            effectiveInputBudget: remainingForHistory,
            allowRestoreTool: !workspace.tools.isEmpty
        )
        try checkpoint()

        var assembled: [LLMMessage] = []
        if !staticPrefix.isEmpty { assembled.append(.system(staticPrefix)) }
        assembled.append(contentsOf: reFoldPlan.messages)
        if !workspace.text.isEmpty { assembled.append(.user(workspace.text)) }
        if !cleanInstruction.isEmpty { assembled.append(.user(cleanInstruction)) }
        assembled.append(contentsOf: fragmentMessages)

        let finalMessages = workspace.tools.isEmpty
            ? PromptPrimitives.mergeConsecutiveNonSystemRoles(assembled)
            : assembled
        let estimated = TokenEstimator.estimate(messages: finalMessages)
            + (ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)

        var sourceIds = workspace.sourceIds
        sourceIds.append(contentsOf: collectMetadataSourceIDs(
            config: snapshot.config,
            inlineTailAnchor: inlineTailAnchor,
            ephemeralTailInstruction: ephemeralTailInstruction
        ))

        let promptCacheKey = "muse-\(snapshot.projectID)-\(PromptPrimitives.shortHash(staticPrefix))"
        return MusePreparedPrompt(
            messages: finalMessages,
            sourceIds: sourceIds,
            omittedHistoryMessages: reFoldPlan.foldedTurnCount,
            estimatedInputTokens: estimated,
            tools: workspace.tools,
            updatedReFoldBoundary: reFoldPlan.updatedBoundary,
            toolHistory: workspace.tools.isEmpty ? [] : actionContext.history,
            ephemeralTailInstruction: ephemeralTailInstruction,
            promptCacheKey: promptCacheKey,
            hasContinuationTailTuple: !fragmentMessages.isEmpty,
            mode: mode,
            toolManuscript: workspace.tools.isEmpty ? "" : snapshot.manuscript,
            toolCausalLimit: workspace.tools.isEmpty ? nil : snapshot.continuationAnchor,
            toolIndex: workspace.toolIndex,
            frozenSystemPrefix: staticPrefix,
            recallBudgetTokens: workspace.recallBudgetTokens,
            recallPassageCount: workspace.recallPassageCount,
            deliveredParagraphNumbers: workspace.deliveredParagraphNumbers
        )
    }

    // MARK: - 组装阶段

    private static func extractActionContext(
        from snapshot: MusePromptSnapshot,
        reasoningPolicy: ReasoningContextPolicy
    ) -> ActionContext {
        switch snapshot.action {
        case .send(let instruction):
            return ActionContext(
                history: PromptPrimitives.llmMessages(
                    from: snapshot.messages,
                    reasoningPolicy: reasoningPolicy
                ),
                userInstruction: instruction,
                continuationFragment: nil
            )
        case .continueWriting:
            if let last = snapshot.messages.last,
               last.role == .assistant,
               last.contextMode == .normal {
                return ActionContext(
                    history: PromptPrimitives.llmMessages(
                        from: Array(snapshot.messages.dropLast()),
                        reasoningPolicy: reasoningPolicy
                    ),
                    userInstruction: nil,
                    continuationFragment: last.content
                )
            }
            return ActionContext(
                history: PromptPrimitives.llmMessages(
                    from: snapshot.messages,
                    reasoningPolicy: reasoningPolicy
                ),
                userInstruction: MusePromptLibrary.continueLatestBubbleInstruction,
                continuationFragment: nil
            )
        case .regenerate(let index):
            let prefix = index > 0
                ? Array(snapshot.messages[..<min(index, snapshot.messages.count)])
                : []
            var regenHistory = PromptPrimitives.llmMessages(
                from: prefix,
                reasoningPolicy: reasoningPolicy
            )
            var extractedInstruction: String?
            var continuationFragment: String?
            if let last = regenHistory.last, last.role == .assistant {
                regenHistory.removeLast()
                continuationFragment = last.content
            } else if let last = regenHistory.last, last.role == .user {
                regenHistory.removeLast()
                extractedInstruction = last.content
            }
            return ActionContext(
                history: regenHistory,
                userInstruction: extractedInstruction,
                continuationFragment: continuationFragment
            )
        }
    }

    private static func resolveExplicitTail(
        for bodyRange: PromptBodyRange,
        causalPrefix: String
    ) -> String? {
        switch bodyRange {
        case .tail(let count), .anchorPrefix(let count):
            return UTF16Boundary.codePointTail(causalPrefix, limit: max(1, count))
        case .full:
            return nil
        }
    }

    private static func resolvePromptMode(
        snapshot: MusePromptSnapshot,
        causalPrefix: String,
        rawTailLimit: Int,
        explicitTail: String?,
        enableTools: Bool
    ) -> MusePromptMode {
        let isWholeMode = explicitTail != nil
            || snapshot.bodyPromptSendWhole
            || causalPrefix.unicodeScalars.count <= rawTailLimit
        if isWholeMode { return .wholeManuscript }
        return enableTools ? .longTool : .longFallback
    }

    private static func buildWholeManuscriptWorkspace(
        causalPrefix: String,
        explicitTail: String?,
        continuationAnchor: Int?,
        inlineTailAnchor: String?
    ) -> WorkspaceAssembly {
        let bodyText = explicitTail ?? causalPrefix
        var sourceIds: [String] = ["body:authoritative"]
        let rangeLabel: String
        if let explicitTail {
            rangeLabel = "末尾 \(explicitTail.unicodeScalars.count) 字（截至续写锚点）"
            sourceIds.append("body:trimmed")
        } else if continuationAnchor != nil {
            rangeLabel = "全文（截至续写锚点）"
        } else {
            rangeLabel = "全文"
        }
        var sections: [String] = []
        if !bodyText.isEmpty {
            sections.append(MusePromptLibrary.render(MusePromptLibrary.authoritativeBodyTemplate, [
                "范围": rangeLabel,
                "正文": bodyText,
            ]))
        }
        if let inlineTailAnchor {
            sections.append(inlineTailAnchor)
        }
        return WorkspaceAssembly(
            text: sections.joined(separator: "\n\n"),
            sourceIds: sourceIds,
            tools: [],
            toolIndex: nil,
            recallBudgetTokens: 0,
            recallPassageCount: 0,
            deliveredParagraphNumbers: []
        )
    }

    private static func buildRecallWorkspace(
        snapshot: MusePromptSnapshot,
        causalPrefix: String,
        rawTail: String,
        staticPrefix: String,
        cleanInstruction: String,
        continuationFragment: String?,
        inlineTailAnchor: String?,
        ephemeralTailInstruction: String?,
        enableTools: Bool,
        budget: Int
    ) -> WorkspaceAssembly {
        let index: ManuscriptRecallIndex
        if let recallIndexCache = snapshot.recallIndexCache {
            index = recallIndexCache.index(
                manuscript: snapshot.manuscript,
                continuationAnchor: snapshot.continuationAnchor
            )
        } else {
            index = ManuscriptRecallIndex(causalPrefix: causalPrefix)
        }
        let reservedBeforeWorkspace = estimateStatic(
            prefix: staticPrefix,
            instruction: cleanInstruction,
            continuationFragment: continuationFragment
        ) + (ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)
        let historyReserve = min(max(600, budget * 20 / 100), 8_000)
        let baseAvailable = max(0, budget - reservedBeforeWorkspace - historyReserve)

        let tocRaw = index.tableOfContents(maxChapters: 160)
        let tocBudget = min(
            TokenEstimator.estimate(tocRaw),
            max(120, min(budget * 8 / 100, max(120, baseAvailable / 4)))
        )
        let toc = trimLines(tocRaw, maxTokens: tocBudget)
        let tocTokens = TokenEstimator.estimate(toc)
        let inlineAnchorTokens = inlineTailAnchor.map { TokenEstimator.estimate($0) } ?? 0
        let instructionText = enableTools ? toolInstruction : fallbackInstruction
        let instructionTokens = TokenEstimator.estimate(instructionText)
        let dynamicAvailable = max(0, baseAvailable - tocTokens - inlineAnchorTokens - instructionTokens)
        let tailTarget = min(TokenEstimator.estimate(rawTail), dynamicAvailable)
        var tailText = tailTarget > 0 ? TokenEstimator.trimTail(rawTail, toTokens: tailTarget) : ""
        let actualTailTokens = tailText.isEmpty ? 0 : TokenEstimator.estimate(tailText)
        let recallCap = enableTools ? Self.toolRecallCapTokens : Self.fallbackRecallCapTokens
        let recallTarget = min(recallCap, max(0, dynamicAvailable - actualTailTokens))

        let recallQuery = buildRecallQuery(
            instruction: cleanInstruction,
            continuationFragment: continuationFragment,
            tailText: rawTail
        )
        let passages: [RecalledPassage]
        if recallTarget > 0, !recallQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            passages = index.recallCompletePassages(
                query: recallQuery,
                tailText: tailText,
                causalLimit: nil,
                tokenBudget: recallTarget,
                highConfidenceOnly: enableTools
            )
        } else {
            passages = []
        }

        let recallSection = formatRecallSection(passages: passages, enableTools: enableTools)
        var deliveredParagraphNumbers = Set<Int>()
        for passage in passages {
            deliveredParagraphNumbers.formUnion(passage.startParagraph...passage.endParagraph)
        }

        var workspaceText = composeRecallWorkspaceText(
            toc: toc,
            recallSection: recallSection,
            tailText: tailText,
            inlineTailAnchor: inlineTailAnchor,
            instructionText: instructionText
        )
        if TokenEstimator.estimate(workspaceText) > baseAvailable, !tailText.isEmpty {
            let excess = TokenEstimator.estimate(workspaceText) - baseAvailable
            let reducedTailTokens = max(0, TokenEstimator.estimate(tailText) - excess)
            tailText = reducedTailTokens > 0
                ? TokenEstimator.trimTail(tailText, toTokens: reducedTailTokens)
                : ""
            workspaceText = composeRecallWorkspaceText(
                toc: toc,
                recallSection: recallSection,
                tailText: tailText,
                inlineTailAnchor: inlineTailAnchor,
                instructionText: instructionText
            )
        }
        if !tailText.isEmpty {
            deliveredParagraphNumbers.formUnion(index.paragraphNumbersCovered(by: tailText))
        }

        var sourceIds: [String] = ["recall:toc"]
        if enableTools {
            if !passages.isEmpty { sourceIds.append("recall:preflight") }
        } else {
            sourceIds.append("recall:complete")
        }
        if !tailText.isEmpty { sourceIds.append("body:tail") }
        if !passages.isEmpty {
            sourceIds.append(contentsOf: passages.map { "recall:passage:\($0.id)" })
        }

        return WorkspaceAssembly(
            text: workspaceText,
            sourceIds: sourceIds,
            tools: enableTools ? MuseRecallTools.definitions : [],
            toolIndex: enableTools ? index : nil,
            recallBudgetTokens: recallTarget,
            recallPassageCount: passages.count,
            deliveredParagraphNumbers: deliveredParagraphNumbers
        )
    }

    private static func composeRecallWorkspaceText(
        toc: String,
        recallSection: String,
        tailText: String,
        inlineTailAnchor: String?,
        instructionText: String
    ) -> String {
        var sections: [String] = []
        if !toc.isEmpty { sections.append(toc) }
        if !recallSection.isEmpty { sections.append(recallSection) }
        if !tailText.isEmpty {
            sections.append("【当前正文尾段｜用于直接衔接】\n\(tailText)")
        }
        if let inlineTailAnchor { sections.append(inlineTailAnchor) }
        sections.append(instructionText)
        return sections.joined(separator: "\n\n")
    }

    private static func collectMetadataSourceIDs(
        config: MusePromptConfig,
        inlineTailAnchor: String?,
        ephemeralTailInstruction: String?
    ) -> [String] {
        var ids: [String] = []
        if !config.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ids.append("preset:global")
        }
        for skill in config.skills where skill.enabled
            && !skill.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ids.append("skill:\(skill.id)")
        }
        if !config.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ids.append("preference:style")
        }
        if let inlineTailAnchor, !inlineTailAnchor.isEmpty {
            ids.append("preset:tail-anchor")
        }
        if ephemeralTailInstruction?.isEmpty == false {
            ids.append("preset:tail-anchor")
        }
        return ids
    }

    // MARK: - 预算重试

    /// 预算超限时裁剪正文尾部并重新组装，保留原始 manuscript 与 continuationAnchor。
    public static func retryAfterTrimming(_ snapshot: MusePromptSnapshot) throws -> MusePromptRetryResult {
        try Task.checkCancellation()
        var full = snapshot
        full.explicitBodyRange = .full
        let preparedFull = try prepareCancellable(full)
        try Task.checkCancellation()
        if preparedFull.estimatedInputTokens <= snapshot.inputBudget {
            return .prepared(preparedFull)
        }

        let causalPrefix = ManuscriptRecallIndex.causalPrefix(
            of: snapshot.manuscript,
            before: snapshot.continuationAnchor
        )
        let rawTailLimit = max(256, snapshot.bodyPromptTailCodePoints)
        let isLongMode = snapshot.explicitBodyRange == .full
            && !snapshot.bodyPromptSendWhole
            && causalPrefix.unicodeScalars.count > rawTailLimit
        if isLongMode {
            // 长文召回模式下收缩尾段预算以保留工具与召回模式，不降级为全量正文模式。
            var next = snapshot
            var nextTailLimit = max(256, rawTailLimit * 2 / 3)
            for _ in 0..<4 {
                next.bodyPromptTailCodePoints = nextTailLimit
                let prepared = try prepareCancellable(next)
                try Task.checkCancellation()
                if prepared.estimatedInputTokens <= snapshot.inputBudget {
                    return .prepared(prepared)
                }
                guard nextTailLimit > 256 else {
                    return .stillTooLarge(characters: nextTailLimit)
                }
                nextTailLimit = max(256, nextTailLimit / 2)
            }
            return .stillTooLarge(characters: nextTailLimit)
        }

        let baselineTailText: String
        if snapshot.bodyPromptSendWhole || causalPrefix.unicodeScalars.count <= rawTailLimit {
            baselineTailText = causalPrefix
        } else {
            baselineTailText = UTF16Boundary.codePointTail(
                causalPrefix,
                limit: rawTailLimit
            )
        }

        let excess = preparedFull.estimatedInputTokens - snapshot.inputBudget
        var bodyBudget = max(
            256,
            TokenEstimator.estimate(baselineTailText) - max(excess, 0)
        )
        var trimmed = try MuseBudgeting.trimTail(baselineTailText, toTokens: bodyBudget)
        try Task.checkCancellation()
        guard !trimmed.isEmpty, trimmed != baselineTailText else {
            return .cannotTrim
        }

        var next = snapshot
        for _ in 0..<4 {
            next.explicitBodyRange = .tail(count: trimmed.unicodeScalars.count)
            let prepared = try prepareCancellable(next)
            try Task.checkCancellation()
            if prepared.estimatedInputTokens <= snapshot.inputBudget {
                return .prepared(prepared)
            }
            let over = prepared.estimatedInputTokens - snapshot.inputBudget
            let reducedBudget = bodyBudget - max(32, over + 16)
            guard reducedBudget >= 64 else {
                return .stillTooLarge(characters: trimmed.count)
            }
            let retrimmed = try MuseBudgeting.trimTail(
                baselineTailText,
                toTokens: reducedBudget
            )
            try Task.checkCancellation()
            guard !retrimmed.isEmpty, retrimmed != trimmed else {
                return .stillTooLarge(characters: trimmed.count)
            }
            bodyBudget = reducedBudget
            trimmed = retrimmed
        }
        return .stillTooLarge(characters: trimmed.count)
    }
}

/// 将正文裁剪至 token 预算内，保留末尾。
public enum MuseBudgeting {
    public static func trimTail(_ text: String, toTokens budget: Int) throws -> String {
        try Task.checkCancellation()
        return TokenEstimator.trimTail(text, toTokens: budget)
    }
}
