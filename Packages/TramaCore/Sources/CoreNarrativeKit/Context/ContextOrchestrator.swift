import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 尾部场次正文截取档位，兼顾局部衔接连贯性与上下文窗口预算。
public enum ManuscriptTailTier: Int, Codable, Hashable, CaseIterable, Sendable {
    case short = 2_000
    case standard = 6_000
    case long = 12_000

    public static func from(codePoints: Int) -> ManuscriptTailTier {
        if codePoints <= 3_000 { return .short }
        if codePoints <= 8_500 { return .standard }
        return .long
    }
}

/// 缓存优先三段式上下文编排产物：分离冻结系统前缀、历史交互流与尾部动态工作区，
/// 并按渠道能力决定携带只读工具契约或启用本地预检索回填。
public struct OrchestratedPrompt: Sendable {
    public var messages: [LLMMessage]
    public var frozenSystemPrefix: String
    public var tools: [LLMToolDefinition]
    public var updatedReFoldBoundary: ReFoldBoundary
    public var foldedTurnCount: Int = 0
    public var onStageEntityIDs: Set<String>
    public var usedFallbackBM25: Bool
    public var estimatedInputTokens: Int
    public var ephemeralTailInstruction: String? = nil
    public var didInjectTailPresetAnchor: Bool = false

    public init(
        messages: [LLMMessage],
        frozenSystemPrefix: String,
        tools: [LLMToolDefinition],
        updatedReFoldBoundary: ReFoldBoundary,
        foldedTurnCount: Int = 0,
        onStageEntityIDs: Set<String>,
        usedFallbackBM25: Bool,
        estimatedInputTokens: Int,
        ephemeralTailInstruction: String? = nil,
        didInjectTailPresetAnchor: Bool = false
    ) {
        self.messages = messages
        self.frozenSystemPrefix = frozenSystemPrefix
        self.tools = tools
        self.updatedReFoldBoundary = updatedReFoldBoundary
        self.foldedTurnCount = foldedTurnCount
        self.onStageEntityIDs = onStageEntityIDs
        self.usedFallbackBM25 = usedFallbackBM25
        self.estimatedInputTokens = estimatedInputTokens
        self.ephemeralTailInstruction = ephemeralTailInstruction
        self.didInjectTailPresetAnchor = didInjectTailPresetAnchor
    }
}

/// 三段式上下文编排器：
/// - 前缀：固定指令、文风基石与常驻世界观，提高 KV-Cache 命中；
/// - 中段：由 ReFold 维护追加式可逆边界；
/// - 尾部：紧贴用户指令注入卷纲、参考资料、在场状态与尾段正文。
public enum ContextOrchestrator {

    public static let maxTailPresetReinforcementChars = 1_500

    private struct ReFoldBudgetInput {
        let history: [LLMMessage]
        let boundary: ReFoldBoundary
        let config: NarrativePromptConfig
        let frozenSystemPrefix: String
        let tailText: String
        let queryConeBlock: String
        let povConstraint: String?
        let cleanInstruction: String
        let inputBudget: Int
        let enableTools: Bool
    }

    private struct TailWorkspaceOutput {
        let sections: [String]
        let usedFallbackBM25: Bool
        let ephemeralTailInstruction: String?
        let didInjectTailPresetAnchor: Bool
    }

    public static func compose(
        workspace: NarrativeState,
        manuscript: String,
        history: [LLMMessage],
        userInstruction: String?,
        config: NarrativePromptConfig,
        enabledUniverseEntryIDs: [String],
        continuationAnchor: Int? = nil,
        sceneBoundaryOffset: Int? = nil,
        tailTier: ManuscriptTailTier = .standard,
        tailCodePointLimitOverride: Int? = nil,
        inputBudget: Int,
        enableTools: Bool,
        povCharacterID: String? = nil,
        bm25Index: ManuscriptIndex.IncrementalBM25Index? = nil,
        useOutOfBandTailInstruction: Bool = false
    ) -> OrchestratedPrompt {
        let state = workspace.currentState()
        let enabledUniverses = config.enabledUniverseEntries(for: enabledUniverseEntryIDs)
        let resolvedPOVID = povCharacterID.flatMap {
            state.entityPages[$0]?.enabled == true ? $0 : nil
        }
        let povFilter = POVBlindSpotFilter(povCharacterID: resolvedPOVID, state: state)
        let effectiveState = povFilteredSnapshot(state, povCharacterID: resolvedPOVID)
        let bookIndex = enableTools ? effectiveState.bookIndexLines(maxLines: 80) : []
        let alwaysOnLorePages = effectiveState.entityPages.values.filter {
            $0.enabled && $0.kind == .lore && $0.activationMode == .always
        }
        let effectiveStyle = resolveEffectiveStyle(workspace: workspace, config: config)
        let frozenSystemPrefix = buildFrozenSystemPrefix(
            globalPreset: config.globalPreset,
            aiFlavorRules: config.aiFlavorRules,
            skills: config.skills,
            universes: enabledUniverses,
            preservedStyle: effectiveStyle,
            alwaysOnLorePages: alwaysOnLorePages
        )

        // 按继续写作锚点执行严格因果截断，并按换场边界过滤前场正文原文。
        let tailSlice = effectiveTailText(
            manuscript: manuscript,
            continuationAnchor: continuationAnchor,
            sceneBoundaryOffset: sceneBoundaryOffset,
            tailTier: tailTier,
            tailCodePointLimitOverride: tailCodePointLimitOverride
        )
        let cleanInstruction = userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scanText = [cleanInstruction, tailSlice.tailText].filter { !$0.isEmpty }.joined(separator: "\n")

        let rawPlannedBeat = workspace.storyGraph.plannedBeatSummary()
        let plannedBeat = rawPlannedBeat.flatMap { povFilter.masks(text: $0) ? nil : $0 }
        let causalAncestors = workspace.storyGraph.causalAncestorSummaries(
            of: workspace.storyGraph.headNodeID,
            limit: 6
        ).filter { !povFilter.masks(text: $0) }
        let queryCone = buildQueryConeBlock(
            state: effectiveState,
            scanText: scanText,
            povCharacterID: resolvedPOVID,
            causalAncestors: causalAncestors,
            plannedBeat: plannedBeat,
            includeInternalID: enableTools,
            includePlannedBeat: false
        )
        let povConstraint = buildPOVConstraintBlock(state: effectiveState, povCharacterID: resolvedPOVID)

        let reFoldPlan = applyReFoldBudget(
            ReFoldBudgetInput(
                history: history,
                boundary: workspace.reFoldBoundary,
                config: config,
                frozenSystemPrefix: frozenSystemPrefix,
                tailText: tailSlice.tailText,
                queryConeBlock: queryCone.block,
                povConstraint: povConstraint,
                cleanInstruction: cleanInstruction,
                inputBudget: inputBudget,
                enableTools: enableTools
            )
        )

        var tailSections = buildOutlineAndIndexSections(
            effectiveState: effectiveState,
            bookIndex: bookIndex,
            enableTools: enableTools
        )
        let prefetch = buildLexicalPrefetchSection(
            workspace: workspace,
            state: effectiveState,
            tailSlice: tailSlice,
            scanText: scanText,
            cleanInstruction: cleanInstruction,
            request: LexicalPrefetchRequest(
                onStageEntityIDs: queryCone.onStageEntityIDs,
                povCharacterID: resolvedPOVID,
                sceneBoundaryOffset: sceneBoundaryOffset,
                inputBudget: inputBudget,
                enableTools: enableTools,
                bm25Index: bm25Index
            )
        )
        if let section = prefetch.section {
            tailSections.append(section)
        }
        if config.corpusEnabled,
           let styleBlock = renderSceneStyleReference(
               effectiveStyle: effectiveStyle,
               tailText: tailSlice.tailText,
               cleanInstruction: cleanInstruction,
               inputBudget: inputBudget
           ) {
            tailSections.append(styleBlock)
        }
        if !queryCone.block.isEmpty {
            tailSections.append(queryCone.block)
        }
        tailSections.append(contentsOf: buildTailBodySections(
            tailSlice: tailSlice,
            continuationAnchor: continuationAnchor
        ))
        if let povConstraint {
            tailSections.append(povConstraint)
        }
        let reinforcement = buildTailReinforcement(
            config: config,
            useOutOfBandTailInstruction: useOutOfBandTailInstruction
        )
        if !reinforcement.section.isEmpty {
            tailSections.append(reinforcement.section)
        }
        if let pacingCorrection = buildDialoguePacingCorrection(
            tailText: tailSlice.tailText,
            userInstruction: cleanInstruction,
            baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
        ) {
            tailSections.append(pacingCorrection)
        }
        if let beatSection = buildPlannedBeatSection(plannedBeat) {
            tailSections.append(beatSection)
        }
        let tailWorkspace = TailWorkspaceOutput(
            sections: tailSections,
            usedFallbackBM25: prefetch.usedFallbackBM25,
            ephemeralTailInstruction: reinforcement.ephemeral,
            didInjectTailPresetAnchor: reinforcement.didInject
        )

        var assembled: [LLMMessage] = []
        if !frozenSystemPrefix.isEmpty {
            assembled.append(.system(frozenSystemPrefix))
        }
        assembled.append(contentsOf: reFoldPlan.messages)
        let fixedOverhead = TokenEstimator.estimate(messages: assembled)
            + (cleanInstruction.isEmpty ? 0 : TokenEstimator.estimate(cleanInstruction))
            + (tailWorkspace.ephemeralTailInstruction.map { TokenEstimator.estimate($0) } ?? 0)
        let maxTailWorkspaceTokens = max(256, inputBudget - fixedOverhead)
        let fittedTailSections = fitTailSectionsToBudget(
            tailWorkspace.sections,
            maxTokens: maxTailWorkspaceTokens
        )
        let tailBody = fittedTailSections.joined(separator: "\n\n")
        if !tailBody.isEmpty {
            assembled.append(.user(tailBody))
        }
        if !cleanInstruction.isEmpty {
            assembled.append(.user(cleanInstruction))
        }

        let finalMessages = enableTools
            ? mergeConsecutiveUserMessages(assembled)
            : mergeConsecutiveNonSystemRoles(assembled)
        return OrchestratedPrompt(
            messages: finalMessages,
            frozenSystemPrefix: frozenSystemPrefix,
            tools: enableTools ? NarrativeReadTools.definitions : [],
            updatedReFoldBoundary: reFoldPlan.updatedBoundary,
            foldedTurnCount: reFoldPlan.foldedTurnCount,
            onStageEntityIDs: queryCone.onStageEntityIDs,
            usedFallbackBM25: tailWorkspace.usedFallbackBM25,
            estimatedInputTokens: TokenEstimator.estimate(messages: finalMessages),
            ephemeralTailInstruction: tailWorkspace.ephemeralTailInstruction,
            didInjectTailPresetAnchor: tailWorkspace.didInjectTailPresetAnchor
        )
    }

    private static func resolveEffectiveStyle(
        workspace: NarrativeState,
        config: NarrativePromptConfig
    ) -> StyleDistillation {
        var effectiveStyle = workspace.preservedStyle
        guard config.corpusEnabled else {
            effectiveStyle.centroidExemplar = nil
            effectiveStyle.exemplars = []
            return effectiveStyle
        }
        var mergedExemplars: [CorpusEntry] = []
        var seenKeys = Set<String>()
        let candidates = workspace.preservedStyle.exemplars
            + config.corpusLibraries
                .filter(\.enabled)
                .flatMap(\.entries)
        for entry in candidates {
            let trimmedText = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedText.isEmpty else { continue }
            let key = "\(entry.title)\u{1F}\(trimmedText)"
            guard seenKeys.insert(key).inserted else { continue }
            mergedExemplars.append(entry)
        }
        effectiveStyle.exemplars = mergedExemplars
        return effectiveStyle
    }

    private static func applyReFoldBudget(_ input: ReFoldBudgetInput) -> ReFoldPlan {
        let systemTokens = input.frozenSystemPrefix.isEmpty ? 0 : TokenEstimator.estimate(input.frozenSystemPrefix)
        // 基于稳定预算份额计算历史窗口，避免单轮尾部或指令字数抖动导致 ReFold 边界频繁失效。
        let remainingAfterSystem = max(0, input.inputBudget - systemTokens)
        let stableTailReserve = max(1_600, remainingAfterSystem * 35 / 100)
        let historyBudget = max(
            1_024,
            remainingAfterSystem - stableTailReserve
        )
        return ReFoldManager.apply(
            history: input.history,
            boundary: input.boundary,
            effectiveInputBudget: historyBudget,
            allowRestoreTool: input.enableTools
        )
    }

    private static func fitTailSectionsToBudget(
        _ sections: [String],
        maxTokens: Int
    ) -> [String] {
        guard !sections.isEmpty else { return [] }
        let total = TokenEstimator.estimate(sections.joined(separator: "\n\n"))
        guard total > maxTokens else { return sections }
        var kept = sections
        while kept.count > 1, TokenEstimator.estimate(kept.joined(separator: "\n\n")) > maxTokens {
            kept.removeFirst()
        }
        if kept.count == 1, TokenEstimator.estimate(kept[0]) > maxTokens {
            kept[0] = TokenEstimator.trimTail(kept[0], toTokens: maxTokens)
        }
        return kept
    }

    private static func buildOutlineAndIndexSections(
        effectiveState: NarrativeSnapshot,
        bookIndex: [String],
        enableTools: Bool
    ) -> [String] {
        // 尾部顺序：参考资料 → 当前场次正文与续写锚点 → 文风例证、视角约束、尾部锚定、节奏纠偏、本幕目标 → 用户指令。
        var sections: [String] = []
        let cleanVolumes = effectiveState.pyramid.volumeOneLiners
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanVolumes.isEmpty {
            sections.append("【全书卷纲脉络】\n" + cleanVolumes.prefix(12).map { "- \($0)" }.joined(separator: "\n"))
        }

        if enableTools, !bookIndex.isEmpty {
            sections.append(
                "【全书实体与伏笔索引目录（细节可按需调用 read_entity_page / grep_manuscript 查阅）】\n"
                    + bookIndex.prefix(80).joined(separator: "\n")
            )
        }
        return sections
    }

    private static func buildTailBodySections(
        tailSlice: TailSlice,
        continuationAnchor: Int?
    ) -> [String] {
        var sections: [String] = []
        let tailText = tailSlice.tailText
        if !tailText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("【当前场次正文】\n" + tailText)
        }
        // 指定续写锚点激活时显式注入锚点尾段，供模型精准定位续写起点。
        if continuationAnchor != nil, !tailSlice.causalPrefix.isEmpty {
            let anchorTail = UTF16Boundary.codePointTail(tailSlice.causalPrefix, limit: 200)
            sections.append(
                PromptTemplate.render(PromptLibrary.continuationAnchorTemplate, ["锚点文本": anchorTail])
            )
        }
        return sections
    }

    private static func buildTailReinforcement(
        config: NarrativePromptConfig,
        useOutOfBandTailInstruction: Bool
    ) -> (section: String, ephemeral: String?, didInject: Bool) {
        guard config.reinforceStyleAtTail else {
            return ("", nil, false)
        }
        let tailReinforcement = buildTailPresetReinforcement(globalPreset: config.globalPreset)
        guard !tailReinforcement.isEmpty else {
            return ("", nil, false)
        }
        if useOutOfBandTailInstruction {
            return ("", tailReinforcement, true)
        }
        return (tailReinforcement, nil, true)
    }

    private static func buildPlannedBeatSection(_ plannedBeat: String?) -> String? {
        guard let cleanBeat = plannedBeat?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleanBeat.isEmpty
        else {
            return nil
        }
        return "【本幕待写目标】\n- \(cleanBeat)"
    }

    /// 文风范例放在正文之后；正文不足时用全书质心补位。
    private static func renderSceneStyleReference(
        effectiveStyle: StyleDistillation,
        tailText: String,
        cleanInstruction: String,
        inputBudget: Int
    ) -> String? {
        let centroidID = effectiveStyle.centroidExemplar?.id
        let sceneEntries = centroidID.map { id in
            effectiveStyle.exemplars.filter { $0.id != id }
        } ?? effectiveStyle.exemplars
        if let rendered = renderStyleBlock(
            entries: sceneEntries,
            libraryID: "preserved-exemplars",
            libraryName: "场景示范",
            tailText: tailText,
            cleanInstruction: cleanInstruction,
            inputBudget: inputBudget,
            baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
        ) {
            return rendered
        }
        guard tailText.count < 1_000,
              let centroid = effectiveStyle.centroidExemplar,
              !centroid.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return renderStyleBlock(
            entries: [centroid],
            libraryID: "preserved-centroid",
            libraryName: "全书质心",
            tailText: tailText,
            cleanInstruction: cleanInstruction,
            inputBudget: inputBudget,
            baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
        )
    }

    private static func renderStyleBlock(
        entries: [CorpusEntry],
        libraryID: String,
        libraryName: String,
        tailText: String,
        cleanInstruction: String,
        inputBudget: Int,
        baselineDialogueRatio: Double?
    ) -> String? {
        guard !entries.isEmpty else { return nil }
        let corpusEntries = entries.map { entry in
            StyleCorpusSample(
                libraryID: libraryID,
                libraryName: libraryName,
                entryID: entry.id,
                entryName: entry.title,
                category: "仿写样本",
                text: entry.text,
                registerProfile: entry.registerProfile
            )
        }
        let reference = StyleDistiller.styleReferenceBlock(
            from: corpusEntries,
            maxSamples: 1,
            tokenBudget: max(256, inputBudget / 6),
            instructionText: cleanInstruction.isEmpty ? nil : cleanInstruction,
            queryText: UTF16Boundary.codePointTail(tailText, limit: 800),
            baselineDialogueRatio: baselineDialogueRatio
        )
        guard let rendered = reference.block?.rendered, !rendered.isEmpty else { return nil }
        return rendered
    }

    /// 尾段对白偏密且本轮未要求写对话时，在尾部追加 1 句节奏提示；不改动 Tier 0 前缀。
    public static func buildDialoguePacingCorrection(
        tailText: String,
        userInstruction: String,
        baselineDialogueRatio: Double?
    ) -> String? {
        guard !StyleDistiller.requestsDialogue(userInstruction) else { return nil }

        let recentTail = UTF16Boundary.codePointTail(tailText, limit: 1_500)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard recentTail.count >= 180 else { return nil }

        let tailRatio = StyleDistiller.dialogueRatio(of: recentTail)
        let consecutiveDialogue = StyleDistiller.trailingConsecutiveDialogueParagraphs(in: recentTail)
        let ratioThreshold = baselineDialogueRatio.map { min(0.45, max(0.32, $0 + 0.12)) } ?? 0.38

        guard tailRatio > ratioThreshold || consecutiveDialogue >= 4 else { return nil }
        return "【本轮节奏调整】\n- 上文对白比例偏高，本段转为动作、环境细节与叙述推进，适当精简直接引语。"
    }

    /// 构建选区改写提示词：注入全局预设、仿写模板、文风规范、POV 约束、Query-Cone 与前后文衔接。
    public static func buildRewritePrompt(
        workspace: NarrativeState?,
        manuscript: String,
        range: NSRange,
        selection: String,
        instruction: String,
        config: NarrativePromptConfig
    ) -> [LLMMessage] {
        let rewriteRule = "仅改写【待改写片段】，完整保留未要求改动的人物事实、视角、时态与上下文衔接。仅输出改写后的纯文本片段本身，省去引号、Markdown 标记、前后文与解释文字。"
        let tierZeroPrompt = PromptComposer.systemPrompt(from: PromptComposer.tierZeroBlocks(
            globalPreset: config.globalPreset,
            skills: config.skills,
            aiFlavorRules: config.aiFlavorRules,
            imitationTemplate: workspace?.preservedStyle.styleTemplate ?? ""
        ))
        let systemPrompt = [rewriteRule, tierZeroPrompt]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        let (beforeContext, afterContext) = PromptPrimitives.rewriteContext(
            manuscript: manuscript,
            range: range
        )
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        var leadingSections: [String] = []
        if let workspace {
            let rawState = workspace.currentState()
            let resolvedPOVID = workspace.activePOVCharacterID.flatMap {
                rawState.entityPages[$0]?.enabled == true ? $0 : nil
            }
            let state = povFilteredSnapshot(rawState, povCharacterID: resolvedPOVID)
            let scanText = [beforeContext, selection, cleanInstruction]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let cone = buildQueryConeBlock(
                state: state,
                scanText: scanText,
                povCharacterID: resolvedPOVID
            )
            if let povConstraint = buildPOVConstraintBlock(state: state, povCharacterID: resolvedPOVID) {
                leadingSections.append(povConstraint)
            }
            if !cone.block.isEmpty {
                leadingSections.append(cone.block)
            }
        }

        let userMessage = PromptPrimitives.rewriteUserMessage(
            beforeContext: beforeContext,
            selection: selection,
            afterContext: afterContext,
            instruction: instruction,
            leadingSections: leadingSections
        )

        return [
            .system(systemPrompt),
            .user(userMessage),
        ]
    }

    /// 工具路径下仅合并相邻 `.user` 消息，完整保留 `.assistant(toolCalls)` 与 `.tool` 配对。
    private static func mergeConsecutiveUserMessages(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for msg in messages {
            if msg.role == .user,
               var last = result.last,
               last.role == .user,
               msg.toolCalls == nil,
               last.toolCalls == nil {
                last.content = last.content.isEmpty
                    ? msg.content
                    : (msg.content.isEmpty ? last.content : last.content + "\n\n" + msg.content)
                result[result.count - 1] = last
            } else {
                result.append(msg)
            }
        }
        return result
    }

    /// 无工具路径下合并连续同角色非 system 消息，满足严格角色交替的兼容网关要求。
    private static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        PromptPrimitives.mergeConsecutiveNonSystemRoles(messages)
    }
}
