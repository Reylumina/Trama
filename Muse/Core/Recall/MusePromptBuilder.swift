import Foundation

/// 一次灵感请求的动作。
enum MusePromptAction: Equatable {
    case send(instruction: String)
    case continueWriting
    case regenerate(beforeIndex: Int)
}

/// 双模式正文召回请求快照；除可选的线程安全索引缓存外均为值类型，可跨线程组装。
struct MusePromptSnapshot {
    var action: MusePromptAction
    var manuscript: String
    var messages: [ChatMessage]
    var settings: AppSettings
    var projectID: String
    var bodyPromptSendWhole: Bool
    var bodyPromptTailCodePoints: Int
    var continuationAnchor: Int?
    var explicitBodyRange: PromptLibrary.BodyRange = .full
    var inputBudget: Int
    var enableReadOnlyTools: Bool? = nil
    var streamingEnabled: Bool = true
    var reFoldBoundary: ReFoldBoundary = ReFoldBoundary()
    var recallIndexCache: RecallIndexCache? = nil
}

enum MusePromptMode: String, Equatable {
    case wholeManuscript
    case longTool
    case longFallback
}

struct MusePreparedPrompt {
    var messages: [LLMMessage]
    var sourceIds: [String]
    var omittedHistoryMessages: Int
    var estimatedInputTokens: Int
    var tools: [LLMToolDefinition] = []
    var updatedReFoldBoundary: ReFoldBoundary? = nil
    var toolHistory: [LLMMessage] = []
    var ephemeralTailInstruction: String? = nil
    var promptCacheKey: String? = nil
    var mode: MusePromptMode = .wholeManuscript
    var toolManuscript: String = ""
    var toolCausalLimit: Int? = nil
    var toolIndex: ManuscriptRecallIndex? = nil
    var frozenSystemPrefix: String = ""
    var recallBudgetTokens: Int = 0
    var recallPassageCount: Int = 0
    var deliveredParagraphNumbers: Set<Int> = []
}

enum MusePromptRetryResult {
    case prepared(MusePreparedPrompt)
    case cannotTrim
    case stillTooLarge(characters: Int)
}

/// 灵感提示词装配器：静态 System 前缀保持稳定，正文按短文全量或长文双模式召回装配。
enum MusePromptBuilder {

    private static let toolRecallCapTokens = 3_200
    private static let fallbackRecallCapTokens = 12_000

    private static let toolInstruction = """
    【只读工具使用说明｜最多 \(MuseRecallTools.maxStepsPerTurn) 轮】
    正文工具只读取续写锚点之前的正文；对话恢复工具用于核对已被折叠的早期步骤：
    1. 定位用 \(MuseRecallTools.searchManuscriptName)(query, regex?, case_sensitive?, chapter?, expand?)：精确优先，默认精确字面匹配，空格分隔多词要求同段共现；精确零命中会自动从限定章扩大到全书，再降级为 BM25F 与短语词法检索。默认最多 8 条，expand=true 展开至 16 条。
    2. 精读用 \(MuseRecallTools.readManuscriptName)(paragraph?, before?, after?, chapter?, start_paragraph?, max_paragraphs?)：用 paragraph 围绕命中段连续读取，或用 chapter 从章首/指定段号整章读取；只按整段边界截断，已展示段落自动折叠不重复输出。
    3. 回看用 \(MuseRecallTools.restoreTurnName)(step_range)：仅当需要核对已被 ReFold 折叠的早期对话步骤时，按步骤编号或闭区间无损复原原文，结果直接追加于上下文末尾。
    4. 命中后必须用 \(MuseRecallTools.readManuscriptName) 拉取连续原文，不得仅凭检索摘要猜测情节、人物与细节。可在同一轮并行发起多个互不依赖的调用，最多 \(MuseRecallTools.maxStepsPerTurn) 轮；无需检索时直接写作，完成后不要复述工具原始输出。
    """

    private static let fallbackInstruction = """
    【长文保底召回说明】
    本轮未启用原生工具。以上章节目录、完整段落召回与当前正文尾段已按预算装配；若未命中需要的前情，依靠已有召回与尾段保持连贯，不得编造未提供的事实。
    """

    // MARK: - 入口

    static func prepare(_ snapshot: MusePromptSnapshot) -> MusePreparedPrompt {
        build(snapshot, checkpoint: {})
    }

    static func prepareCancellable(_ snapshot: MusePromptSnapshot) throws -> MusePreparedPrompt {
        try build(snapshot) {
            try Task.checkCancellation()
        }
    }

    private static func build(
        _ snapshot: MusePromptSnapshot,
        checkpoint: () throws -> Void
    ) rethrows -> MusePreparedPrompt {
        try checkpoint()
        let budget = max(1, snapshot.inputBudget)
        let reasoningPolicy = snapshot.settings.reasoningContextPolicy

        var historyMessages: [LLMMessage]
        let userInstruction: String?
        var continuationFragment: String?

        switch snapshot.action {
        case .send(let instruction):
            historyMessages = PromptComposer.llmMessages(
                from: snapshot.messages,
                reasoningPolicy: reasoningPolicy
            )
            userInstruction = instruction
        case .continueWriting:
            if let last = snapshot.messages.last,
               last.role == .assistant,
               last.contextMode == .normal {
                historyMessages = PromptComposer.llmMessages(
                    from: Array(snapshot.messages.dropLast()),
                    reasoningPolicy: reasoningPolicy
                )
                continuationFragment = last.content
                userInstruction = nil
            } else {
                historyMessages = PromptComposer.llmMessages(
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
            if let last = regenHistory.last, last.role == "assistant" {
                regenHistory.removeLast()
                continuationFragment = last.content
            } else if let last = regenHistory.last, last.role == "user" {
                regenHistory.removeLast()
                extractedInstruction = last.content
            }
            historyMessages = regenHistory
            userInstruction = extractedInstruction
        }
        try checkpoint()

        let staticPrefix = staticSystemPrefix(settings: snapshot.settings)
        let cleanInstruction = userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let usesResponsesAPI = snapshot.settings.activeProvider?.kind == .openAICompatible
            && snapshot.settings.activeProvider?.effectiveWireProtocol == .responses
        let tailAnchorRaw = tailPresetAnchor(settings: snapshot.settings)
        let ephemeralTailInstruction = usesResponsesAPI ? tailAnchorRaw : nil
        let inlineTailAnchor = usesResponsesAPI ? nil : tailAnchorRaw
        try checkpoint()

        let causalPrefix = ManuscriptRecallIndex.causalPrefix(
            of: snapshot.manuscript,
            before: snapshot.continuationAnchor
        )
        let rawTailLimit = max(256, snapshot.bodyPromptTailCodePoints)
        let rawTail = PromptComposer.codePointTail(causalPrefix, limit: rawTailLimit)

        let explicitTail: String?
        if case .tail(let count) = snapshot.explicitBodyRange {
            explicitTail = PromptComposer.codePointTail(causalPrefix, limit: max(1, count))
        } else if case .anchorPrefix(let count) = snapshot.explicitBodyRange {
            explicitTail = PromptComposer.codePointTail(causalPrefix, limit: max(1, count))
        } else {
            explicitTail = nil
        }

        let providerSupportsTools = MuseRecallTools.supportsNativeTools(
            provider: snapshot.settings.activeProvider
        )
        let toolsRequested = snapshot.enableReadOnlyTools ?? snapshot.settings.enableRecallTools
        let enableTools = toolsRequested && providerSupportsTools && snapshot.streamingEnabled
        let isWholeMode = explicitTail != nil
            || snapshot.bodyPromptSendWhole
            || causalPrefix.unicodeScalars.count <= rawTailLimit

        let mode: MusePromptMode
        if isWholeMode {
            mode = .wholeManuscript
        } else if enableTools {
            mode = .longTool
        } else {
            mode = .longFallback
        }
        try checkpoint()

        var tailWorkspace = ""
        var tools: [LLMToolDefinition] = []
        var sourceIds: [String] = []
        var recallBudgetTokens = 0
        var recallPassageCount = 0
        var toolIndex: ManuscriptRecallIndex? = nil
        var deliveredParagraphNumbers = Set<Int>()

        if mode == .wholeManuscript {
            let bodyText = explicitTail ?? causalPrefix
            let rangeLabel: String
            if let explicitTail {
                rangeLabel = "末尾 \(explicitTail.unicodeScalars.count) 字（截至续写锚点）"
                sourceIds.append("body:trimmed")
            } else if snapshot.continuationAnchor != nil {
                rangeLabel = "全文（截至续写锚点）"
            } else {
                rangeLabel = "全文"
            }
            var sections: [String] = []
            if !bodyText.isEmpty {
                sections.append(PromptLibrary.render(PromptLibrary.authoritativeBodyTemplate, [
                    "范围": rangeLabel,
                    "正文": bodyText,
                ]))
            }
            if let inlineTailAnchor {
                sections.append(inlineTailAnchor)
            }
            tailWorkspace = sections.joined(separator: "\n\n")
            sourceIds.insert("body:authoritative", at: 0)
        } else {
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
            let rawTailTokens = TokenEstimator.estimate(rawTail)
            let tailTarget = min(rawTailTokens, dynamicAvailable)
            let recallCap = enableTools ? Self.toolRecallCapTokens : Self.fallbackRecallCapTokens
            let recallTarget = min(recallCap, max(0, dynamicAvailable - tailTarget))
            if enableTools {
                tools = MuseRecallTools.definitions
                toolIndex = index
            }
            recallBudgetTokens = recallTarget

            let recallQuery = buildRecallQuery(
                instruction: cleanInstruction,
                continuationFragment: continuationFragment,
                tailText: rawTail
            )
            var tailText = tailTarget > 0
                ? TokenEstimator.trimTail(rawTail, toTokens: tailTarget)
                : ""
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
            recallPassageCount = passages.count

            let formattedPassages = formatRecalledPassages(passages, enableTools: enableTools)
            let recallSection: String
            if enableTools {
                if passages.isEmpty {
                    recallSection = ""
                } else {
                    recallSection = "【首轮高关联完整段落预检｜按需继续精读】\n\n" + formattedPassages
                }
            } else if passages.isEmpty {
                recallSection = "【高预算段落级完整召回｜连续原文块】\n\n未命中明显的完整召回段落；请以章节目录与当前正文尾段为准。"
            } else {
                recallSection = "【高预算段落级完整召回｜连续原文块】\n\n" + formattedPassages
            }
            if !passages.isEmpty {
                for passage in passages {
                    deliveredParagraphNumbers.formUnion(
                        passage.startParagraph...passage.endParagraph
                    )
                }
            }

            func composeWorkspace(tailText: String) -> String {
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

            tailWorkspace = composeWorkspace(tailText: tailText)
            if TokenEstimator.estimate(tailWorkspace) > baseAvailable, !tailText.isEmpty {
                let excess = TokenEstimator.estimate(tailWorkspace) - baseAvailable
                let reducedTailTokens = max(0, TokenEstimator.estimate(tailText) - excess)
                tailText = reducedTailTokens > 0
                    ? TokenEstimator.trimTail(tailText, toTokens: reducedTailTokens)
                    : ""
                tailWorkspace = composeWorkspace(tailText: tailText)
            }
            if !tailText.isEmpty {
                deliveredParagraphNumbers.formUnion(
                    index.paragraphNumbersCovered(by: tailText)
                )
            }

            sourceIds.append("recall:toc")
            if enableTools {
                if !passages.isEmpty { sourceIds.append("recall:preflight") }
            } else {
                sourceIds.append("recall:complete")
            }
            if !tailText.isEmpty { sourceIds.append("body:tail") }
            if !passages.isEmpty {
                sourceIds.append(contentsOf: passages.map { "recall:passage:\($0.id)" })
            }
        }
        try checkpoint()

        let trimmedFragment = continuationFragment.map {
            PromptComposer.codePointTail($0, limit: 2_000)
        }
        let fragmentMessages: [LLMMessage] = (trimmedFragment?.isEmpty ?? true)
            ? []
            : [
                .assistant(trimmedFragment ?? ""),
                .user(PromptLibrary.continueLastFragmentInstruction),
            ]

        var fixedMessages: [LLMMessage] = []
        if !staticPrefix.isEmpty { fixedMessages.append(.system(staticPrefix)) }
        if !tailWorkspace.isEmpty { fixedMessages.append(.user(tailWorkspace)) }
        if !cleanInstruction.isEmpty { fixedMessages.append(.user(cleanInstruction)) }
        fixedMessages.append(contentsOf: fragmentMessages)
        let fixedTokens = TokenEstimator.estimate(messages: fixedMessages)
            + (ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)
        let remainingForHistory = max(0, budget - fixedTokens)

        let modelContextWindow = snapshot.settings.contextWindowTokens > 0
            ? snapshot.settings.contextWindowTokens
            : TokenEstimator.contextWindow(
                for: snapshot.settings.activeProvider?.resolvedModel ?? ""
            )
        let reFoldPlan = ReFoldManager.apply(
            history: historyMessages,
            boundary: snapshot.reFoldBoundary,
            modelContextWindow: modelContextWindow,
            effectiveInputBudget: remainingForHistory,
            allowRestoreTool: !tools.isEmpty
        )
        let keptHistory = reFoldPlan.messages
        let omitted = reFoldPlan.foldedTurnCount
        try checkpoint()

        var assembled: [LLMMessage] = []
        if !staticPrefix.isEmpty { assembled.append(.system(staticPrefix)) }
        assembled.append(contentsOf: keptHistory)
        if !tailWorkspace.isEmpty { assembled.append(.user(tailWorkspace)) }
        if !cleanInstruction.isEmpty { assembled.append(.user(cleanInstruction)) }
        assembled.append(contentsOf: fragmentMessages)

        let finalMessages = tools.isEmpty
            ? mergeConsecutiveNonSystemRoles(assembled)
            : assembled
        let estimated = TokenEstimator.estimate(messages: finalMessages)
            + (ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)

        if !snapshot.settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceIds.append("preset:global")
        }
        for skill in snapshot.settings.skills where skill.enabled
            && !skill.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceIds.append("skill:\(skill.id)")
        }
        if !snapshot.settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sourceIds.append("rules:ai-flavor")
        }
        if let inlineTailAnchor, !inlineTailAnchor.isEmpty {
            sourceIds.append("preset:tail-anchor")
        }
        if ephemeralTailInstruction?.isEmpty == false {
            sourceIds.append("preset:tail-anchor")
        }

        let promptCacheKey = "muse-\(snapshot.projectID)-\(PromptComposer.shortHash(staticPrefix))"
        return MusePreparedPrompt(
            messages: finalMessages,
            sourceIds: sourceIds,
            omittedHistoryMessages: omitted,
            estimatedInputTokens: estimated,
            tools: tools,
            updatedReFoldBoundary: reFoldPlan.updatedBoundary,
            toolHistory: tools.isEmpty ? [] : historyMessages,
            ephemeralTailInstruction: ephemeralTailInstruction,
            promptCacheKey: promptCacheKey,
            mode: mode,
            toolManuscript: tools.isEmpty ? "" : snapshot.manuscript,
            toolCausalLimit: tools.isEmpty ? nil : snapshot.continuationAnchor,
            toolIndex: toolIndex,
            frozenSystemPrefix: staticPrefix,
            recallBudgetTokens: recallBudgetTokens,
            recallPassageCount: recallPassageCount,
            deliveredParagraphNumbers: deliveredParagraphNumbers
        )
    }

    // MARK: - 静态前缀

    static func staticSystemPrefix(
        settings: AppSettings,
        leading: String? = nil
    ) -> String {
        var parts: [String] = []
        if let leading = leading?.trimmingCharacters(in: .whitespacesAndNewlines),
           !leading.isEmpty {
            parts.append(leading)
        }
        let preset = settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty {
            parts.append(settings.globalPreset)
        }
        for skill in settings.skills where skill.enabled
            && !skill.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(PromptLibrary.render(PromptLibrary.skillBlockTemplate, [
                "技能名": skill.name,
                "技能内容": skill.content,
            ]))
        }
        let flavor = settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            parts.append(PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                "aiFlavorRules": settings.aiFlavorRules,
            ]))
        }
        return parts.joined(separator: "\n\n")
    }

    private static func tailPresetAnchor(settings: AppSettings) -> String? {
        guard settings.reinforceStyleAtTail else { return nil }
        let preset = settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preset.isEmpty else { return nil }
        return "【本轮执行预设（尾部锚定）】\n\(preset)"
    }

    // MARK: - 选区改写

    /// 构建选区改写提示词：注入前后文衔接、全局预设、技能与去 AI 味规范。
    static func buildRewritePrompt(
        manuscript: String,
        range: NSRange,
        selection: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        let system = staticSystemPrefix(
            settings: settings,
            leading: PromptLibrary.rewriteBaseInstruction
        )
        let nsManuscript = manuscript as NSString
        let rawStart = max(0, min(range.location, nsManuscript.length))
        let safeStart = rawStart < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawStart).location
            : rawStart
        let rawEnd = safeStart + min(nsManuscript.length - safeStart, max(0, range.length))
        let safeEnd = rawEnd < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawEnd).location
            : rawEnd
        let beforeContext = PromptComposer.codePointTail(
            nsManuscript.substring(to: safeStart),
            limit: 500
        )
        let afterContext = String(nsManuscript.substring(from: safeEnd).prefix(300))
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        var userSections: [String] = []
        if !beforeContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【上文衔接（仅供衔接，勿重复输出）】\n\(beforeContext)")
        }
        userSections.append("【待改写片段】\n\(selection)")
        if !afterContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【下文衔接（仅供衔接，勿重复输出）】\n\(afterContext)")
        }
        let finalRequirement = cleanInstruction.isEmpty
            ? "保留原意和人物视角，让文字更自然、更有画面感。"
            : cleanInstruction
        userSections.append("【改写要求】\n\(finalRequirement)")

        return [
            .system(system),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    // MARK: - 预算重试

    /// 预算超限时裁剪正文尾部并重新组装，保留原始 manuscript 与 continuationAnchor。
    static func retryAfterTrimming(_ snapshot: MusePromptSnapshot) throws -> MusePromptRetryResult {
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
        let baselineTailText: String
        if snapshot.bodyPromptSendWhole || causalPrefix.unicodeScalars.count <= rawTailLimit {
            baselineTailText = causalPrefix
        } else {
            baselineTailText = PromptComposer.codePointTail(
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

    // MARK: - 内部工具

    static func formatRecalledPassages(
        _ passages: [RecalledPassage],
        enableTools: Bool
    ) -> String {
        guard !passages.isEmpty else { return "" }
        var blocks: [String] = []
        blocks.reserveCapacity(passages.count * 2)
        for (offset, passage) in passages.enumerated() {
            if offset > 0 {
                let previous = passages[offset - 1]
                if previous.chapterNumber == passage.chapterNumber {
                    let omittedStart = previous.endParagraph + 1
                    let omittedEnd = passage.startParagraph - 1
                    if omittedStart <= omittedEnd {
                        blocks.append(omissionMarker(
                            startParagraph: omittedStart,
                            endParagraph: omittedEnd,
                            enableTools: enableTools
                        ))
                    }
                }
            }
            blocks.append(passage.formatted)
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func omissionMarker(
        startParagraph: Int,
        endParagraph: Int,
        enableTools: Bool
    ) -> String {
        let count = endParagraph - startParagraph + 1
        let rangeLabel = count == 1
            ? "第 \(startParagraph) 段"
            : "第 \(startParagraph)–\(endParagraph) 段（共 \(count) 段）"
        if enableTools {
            return "[此处省略\(rangeLabel)；涉及中间情节请调用 \(MuseRecallTools.readManuscriptName) 读取]"
        }
        return "[此处省略\(rangeLabel)，未提供中间原文，不得脑补]"
    }

    private static func estimateStatic(
        prefix: String,
        instruction: String,
        continuationFragment: String?
    ) -> Int {
        var messages: [LLMMessage] = []
        if !prefix.isEmpty { messages.append(.system(prefix)) }
        if !instruction.isEmpty { messages.append(.user(instruction)) }
        if let fragment = continuationFragment, !fragment.isEmpty {
            messages.append(.assistant(PromptComposer.codePointTail(fragment, limit: 2_000)))
            messages.append(.user(PromptLibrary.continueLastFragmentInstruction))
        }
        return TokenEstimator.estimate(messages: messages)
    }

    private static func buildRecallQuery(
        instruction: String,
        continuationFragment: String?,
        tailText: String
    ) -> String {
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanInstruction.isEmpty { return cleanInstruction }
        if let fragment = continuationFragment?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fragment.isEmpty {
            return PromptComposer.codePointTail(fragment, limit: 1_000)
        }
        return PromptComposer.codePointTail(tailText, limit: 1_000)
    }

    private static func trimLines(_ text: String, maxTokens: Int) -> String {
        let safeBudget = max(1, maxTokens)
        guard TokenEstimator.estimate(text) > safeBudget else { return text }
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first else { return "" }
        if TokenEstimator.estimate(first) > safeBudget {
            return TokenEstimator.trimTail(first, toTokens: safeBudget)
        }
        var kept: [String] = [first]
        for line in lines.dropFirst() {
            let candidate = (kept + [line]).joined(separator: "\n")
            if TokenEstimator.estimate(candidate) <= safeBudget {
                kept.append(line)
            } else {
                kept.append("…（章节目录已按上下文预算截断）")
                break
            }
        }
        return kept.joined(separator: "\n")
    }

    private static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for message in messages {
            if message.role != "system",
               var last = result.last,
               last.role == message.role,
               message.toolCalls == nil,
               last.toolCalls == nil {
                last.content = last.content.isEmpty
                    ? message.content
                    : (message.content.isEmpty ? last.content : last.content + "\n\n" + message.content)
                result[result.count - 1] = last
            } else {
                result.append(message)
            }
        }
        return result
    }
}

/// 把正文裁到 token 预算内，保留末尾。
enum MuseBudgeting {
    static func trimTail(_ text: String, toTokens budget: Int) throws -> String {
        guard budget > 0 else { return "" }
        guard TokenEstimator.estimate(text) > budget else { return text }

        var chars = min(text.count, max(64, budget * 9 / 10))
        while chars >= 64 {
            try Task.checkCancellation()
            let start = text.index(text.endIndex, offsetBy: -chars)
            let slice = String(text[start...])
            let trimmed = TokenEstimator.trimTail(slice, toTokens: budget)
            if TokenEstimator.estimate(trimmed) <= budget {
                return trimmed
            }
            chars /= 2
        }
        return ""
    }
}
