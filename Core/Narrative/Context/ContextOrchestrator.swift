import Foundation

/// 尾部场次正文截取档位，兼顾局部衔接连贯性与上下文窗口预算。
enum ManuscriptTailTier: Int, Codable, Hashable, CaseIterable {
    case short = 2_000
    case standard = 6_000
    case long = 12_000

    static func from(codePoints: Int) -> ManuscriptTailTier {
        if codePoints <= 3_000 { return .short }
        if codePoints <= 8_500 { return .standard }
        return .long
    }
}

/// 缓存优先三段式上下文编排产物：分离冻结系统前缀、历史交互流与尾部动态工作区，
/// 并按渠道能力决定携带只读工具契约或启用本地预检索回填。
struct OrchestratedPrompt {
    var messages: [LLMMessage]
    var frozenSystemPrefix: String
    var tools: [LLMToolDefinition]
    var updatedReFoldBoundary: ReFoldBoundary
    var foldedTurnCount: Int = 0
    var onStageEntityIDs: Set<String>
    var usedFallbackBM25: Bool
    var estimatedInputTokens: Int
    var ephemeralTailInstruction: String? = nil
    var didInjectTailPresetAnchor: Bool = false
}

/// 三段式上下文编排器：
/// 将缓慢变化的指令、静态文风基石与常驻世界观固定在系统消息前缀以最大化 KV-Cache 命中，
/// 中段历史交由 ReFold 维持 append-only 可逆边界，仅在尾部动态区注入卷纲、参考资料、在场状态与尾段正文，紧贴用户指令。
enum ContextOrchestrator {

    static let maxTailPresetReinforcementChars = 1_500

    static func compose(
        workspace: NarrativeState,
        manuscript: String,
        history: [LLMMessage],
        userInstruction: String?,
        settings: AppSettings,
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

        let enabledUniverses = settings.enabledUniverseEntries(for: enabledUniverseEntryIDs)
        let bookIndex = enableTools ? state.bookIndexLines(maxLines: 80) : []
        let alwaysOnLorePages = state.entityPages.values.filter {
            $0.enabled && $0.kind == .lore && $0.activationMode == .always
        }

        var effectiveStyle = workspace.preservedStyle
        if settings.corpusEnabled {
            var mergedExemplars: [CorpusEntry] = []
            var seenKeys = Set<String>()
            let candidates = workspace.preservedStyle.exemplars
                + settings.corpusLibraries
                    .filter { $0.enabled && $0.projectID == nil }
                    .flatMap(\.entries)
            for entry in candidates {
                let trimmedText = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedText.isEmpty else { continue }
                let key = "\(entry.title)\u{1F}\(trimmedText)"
                guard seenKeys.insert(key).inserted else { continue }
                mergedExemplars.append(entry)
            }
            effectiveStyle.exemplars = mergedExemplars
            if effectiveStyle.centroidExemplar == nil {
                effectiveStyle.centroidExemplar = mergedExemplars.first
            }
        } else {
            effectiveStyle.centroidExemplar = nil
            effectiveStyle.exemplars = []
        }
        let frozenSystemPrefix = buildFrozenSystemPrefix(
            globalPreset: settings.globalPreset,
            aiFlavorRules: settings.aiFlavorRules,
            skills: settings.skills,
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
        let causalPrefix = tailSlice.causalPrefix
        let causalCutoff = tailSlice.causalCutoff
        let tailText = tailSlice.tailText

        let cleanInstruction = userInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scanText = [cleanInstruction, tailText].filter { !$0.isEmpty }.joined(separator: "\n")

        let resolvedPOVID = povCharacterID.flatMap {
            state.entityPages[$0]?.enabled == true ? $0 : nil
        }
        let effectiveState = povFilteredSnapshot(state, povCharacterID: resolvedPOVID)
        let causalAncestors = workspace.storyGraph.causalAncestorSummaries(
            of: workspace.storyGraph.headNodeID,
            limit: 6
        )
        let plannedBeat = workspace.storyGraph.plannedBeatSummary()
        let queryCone = buildQueryConeBlock(
            state: effectiveState,
            scanText: scanText,
            povCharacterID: resolvedPOVID,
            causalAncestors: causalAncestors,
            plannedBeat: plannedBeat,
            includeInternalID: enableTools,
            includePlannedBeat: false
        )

        let povConstraint = buildPOVConstraintBlock(
            state: effectiveState,
            povCharacterID: resolvedPOVID
        )

        let systemTokens = frozenSystemPrefix.isEmpty ? 0 : TokenEstimator.estimate(frozenSystemPrefix)
        let effectiveWindow = settings.contextWindowTokens > 0
            ? settings.contextWindowTokens
            : TokenEstimator.contextWindow(for: settings.activeProvider?.resolvedModel ?? "")
        // 预留尾部动态工作区（Query-Cone、卷纲、视角约束、预检与指令）的 token 开销，防止 ReFold 漏算导致超预算死锁。
        let estimatedDynamicOverhead = TokenEstimator.estimate(queryCone.block)
            + (povConstraint.map { TokenEstimator.estimate($0) } ?? 0)
            + TokenEstimator.estimate(cleanInstruction)
            + (enableTools ? 900 : 1_600)
        let historyBudget = max(
            1_024,
            inputBudget - systemTokens - TokenEstimator.estimate(tailText) - estimatedDynamicOverhead
        )
        let reFoldPlan = ReFoldManager.apply(
            history: history,
            boundary: workspace.reFoldBoundary,
            modelContextWindow: effectiveWindow,
            effectiveInputBudget: historyBudget,
            allowRestoreTool: enableTools
        )

        // 构建尾部动态工作区（按高注意力分布与续写邻接原则）：
        // 参考资料前置，随后是当前场次正文与续写锚点；文风例证、视角约束、尾部锚定、节奏纠偏与本幕目标依次靠近用户指令。
        var tailSections: [String] = []

        let cleanVolumes = state.pyramid.volumeOneLiners
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanVolumes.isEmpty {
            let cappedVolumes = Array(cleanVolumes.prefix(12))
            tailSections.append("【全书卷纲脉络】\n" + cappedVolumes.map { "- \($0)" }.joined(separator: "\n"))
        }

        if enableTools, !bookIndex.isEmpty {
            let cappedIndex = Array(bookIndex.prefix(80))
            tailSections.append("【全书实体与伏笔索引目录（细节可按需调用 read_entity_page / grep_manuscript 查阅）】\n" + cappedIndex.joined(separator: "\n"))
        }

        let prefetch = buildLexicalPrefetchSection(
            workspace: workspace,
            state: effectiveState,
            onStageEntityIDs: queryCone.onStageEntityIDs,
            povCharacterID: resolvedPOVID,
            causalPrefix: causalPrefix,
            tailText: tailText,
            scanText: scanText,
            cleanInstruction: cleanInstruction,
            causalCutoff: causalCutoff,
            sceneBoundaryOffset: sceneBoundaryOffset,
            inputBudget: inputBudget,
            enableTools: enableTools,
            bm25Index: bm25Index
        )
        if let section = prefetch.section {
            tailSections.append(section)
        }
        let usedFallbackBM25 = prefetch.usedFallbackBM25

        if !queryCone.block.isEmpty {
            tailSections.append(queryCone.block)
        }

        if !tailText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tailSections.append("【当前场次正文】\n" + tailText)
        }

        // 指定续写锚点激活时显式注入锚点尾段，供模型精准定位续写起点。
        if continuationAnchor != nil, !causalPrefix.isEmpty {
            let anchorTail = PromptComposer.codePointTail(causalPrefix, limit: 200)
            tailSections.append(
                PromptLibrary.render(PromptLibrary.continuationAnchorTemplate, [
                    "锚点文本": anchorTail,
                ])
            )
        }

        // 文风范例放在正文之后；正文不足时用全书质心补位。
        if settings.corpusEnabled {
            let centroidID = effectiveStyle.centroidExemplar?.id
            let sceneCandidateEntries = effectiveStyle.exemplars
                .filter { entry in
                    if let centroidID, entry.id == centroidID { return false }
                    return true
                }
                .map { entry in
                    PromptAssembly.Corpus(
                        libraryID: "preserved-exemplars",
                        libraryName: "场景示范",
                        entryID: entry.id,
                        entryName: entry.title,
                        category: "仿写样本",
                        text: entry.text
                    )
                }
            let sceneStyleRef = StyleDistiller.styleReferenceBlock(
                from: sceneCandidateEntries,
                maxSamples: 1,
                tokenBudget: max(256, inputBudget / 6),
                instructionText: cleanInstruction.isEmpty ? nil : cleanInstruction,
                queryText: PromptComposer.codePointTail(tailText, limit: 800),
                baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
            )
            if let renderedStyle = sceneStyleRef.block?.rendered, !renderedStyle.isEmpty {
                tailSections.append(renderedStyle)
            } else if tailText.count < 1_000,
                      let centroid = effectiveStyle.centroidExemplar,
                      !centroid.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let centroidCorpus = PromptAssembly.Corpus(
                    libraryID: "preserved-centroid",
                    libraryName: "全书质心",
                    entryID: centroid.id,
                    entryName: centroid.title,
                    category: "仿写样本",
                    text: centroid.text
                )
                let centroidRef = StyleDistiller.styleReferenceBlock(
                    from: [centroidCorpus],
                    maxSamples: 1,
                    tokenBudget: max(256, inputBudget / 6),
                    instructionText: cleanInstruction.isEmpty ? nil : cleanInstruction,
                    queryText: PromptComposer.codePointTail(tailText, limit: 800),
                    baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
                )
                if let renderedCentroid = centroidRef.block?.rendered, !renderedCentroid.isEmpty {
                    tailSections.append(renderedCentroid)
                }
            }
        }

        if let povConstraint {
            tailSections.append(povConstraint)
        }

        var ephemeralTailInstruction: String?
        var didInjectTailPresetAnchor = false
        if settings.reinforceStyleAtTail {
            let tailReinforcement = buildTailPresetReinforcement(
                globalPreset: settings.globalPreset
            )
            if !tailReinforcement.isEmpty {
                didInjectTailPresetAnchor = true
                if useOutOfBandTailInstruction {
                    ephemeralTailInstruction = tailReinforcement
                } else {
                    tailSections.append(tailReinforcement)
                }
            }
        }

        if let pacingCorrection = buildDialoguePacingCorrection(
            tailText: tailText,
            userInstruction: cleanInstruction,
            baselineDialogueRatio: effectiveStyle.baselineDialogueRatio
        ) {
            tailSections.append(pacingCorrection)
        }

        if let cleanBeat = plannedBeat?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanBeat.isEmpty {
            tailSections.append("【本幕待写目标】\n- \(cleanBeat)")
        }

        var assembled: [LLMMessage] = []
        if !frozenSystemPrefix.isEmpty {
            assembled.append(.system(frozenSystemPrefix))
        }
        assembled.append(contentsOf: reFoldPlan.messages)

        let tailWorkspace = tailSections.joined(separator: "\n\n")
        if !tailWorkspace.isEmpty {
            assembled.append(.user(tailWorkspace))
        }
        if !cleanInstruction.isEmpty {
            assembled.append(.user(cleanInstruction))
        }

        let finalMessages = enableTools ? assembled : mergeConsecutiveNonSystemRoles(assembled)
        let activeTools = enableTools ? NarrativeReadTools.definitions : []

        return OrchestratedPrompt(
            messages: finalMessages,
            frozenSystemPrefix: frozenSystemPrefix,
            tools: activeTools,
            updatedReFoldBoundary: reFoldPlan.updatedBoundary,
            foldedTurnCount: reFoldPlan.foldedTurnCount,
            onStageEntityIDs: queryCone.onStageEntityIDs,
            usedFallbackBM25: usedFallbackBM25,
            estimatedInputTokens: TokenEstimator.estimate(messages: finalMessages),
            ephemeralTailInstruction: ephemeralTailInstruction,
            didInjectTailPresetAnchor: didInjectTailPresetAnchor
        )
    }

    /// 仅在尾段正文对白明显偏密且本轮未要求写对话时，在尾部追加 1 句节奏调整，
    /// 正常密度下返回 nil，不触碰 Tier 0 缓存前缀。
    static func buildDialoguePacingCorrection(
        tailText: String,
        userInstruction: String,
        baselineDialogueRatio: Double?
    ) -> String? {
        let explicitDialogueRequest = ["对话", "对白", "交谈", "争吵", "质问", "谈话", "辩论", "套话", "审问"]
            .contains { userInstruction.contains($0) }
        guard !explicitDialogueRequest else { return nil }

        let recentTail = PromptComposer.codePointTail(tailText, limit: 1_500)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard recentTail.count >= 180 else { return nil }

        let tailRatio = StyleDistiller.dialogueRatio(of: recentTail)
        let consecutiveDialogue = StyleDistiller.trailingConsecutiveDialogueParagraphs(in: recentTail)
        let ratioThreshold = baselineDialogueRatio.map { min(0.45, max(0.32, $0 + 0.12)) } ?? 0.38

        guard tailRatio > ratioThreshold || consecutiveDialogue >= 4 else { return nil }
        return "【本轮节奏调整】\n- 上文对白比例偏高，本段请转为动作、环境细节与叙述推进，减少直接引语，避免连续问答。"
    }

    /// 构建选区改写提示词：注入全局预设、仿写模板、文风规范、POV 约束、Query-Cone 与前后文衔接。
    static func buildRewritePrompt(
        workspace: NarrativeState?,
        manuscript: String,
        range: NSRange,
        selection: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        var systemParts = [
            "只改写【待改写片段】，严格保留未要求改动的人物事实、视角、时态与上下文衔接。只输出改写后的片段本身，不重复上下文、不解释、不加引号、不使用 Markdown、不复述要求。"
        ]
        let preset = settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty {
            systemParts.append(preset)
        }
        for skill in settings.skills {
            if let block = renderedSkillBlock(skill, hasGlobalPreset: !preset.isEmpty) {
                systemParts.append(block)
            }
        }
        if let styleTemplate = workspace?.preservedStyle.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines),
           !styleTemplate.isEmpty {
            systemParts.append("【仿写模板】\n\(styleTemplate)")
        }
        let flavor = settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            systemParts.append("【文风与去 AI 规范】\n\(flavor)")
        }

        let nsManuscript = manuscript as NSString
        let rawStart = max(0, min(range.location, nsManuscript.length))
        let safeStart = rawStart < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawStart).location
            : rawStart
        let rawEnd = safeStart + min(nsManuscript.length - safeStart, max(0, range.length))
        let safeEnd = rawEnd < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawEnd).location
            : rawEnd
        let beforeContext = PromptComposer.codePointTail(nsManuscript.substring(to: safeStart), limit: 500)
        let afterContext = String(nsManuscript.substring(from: safeEnd).prefix(300))
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        var userSections: [String] = []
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
                userSections.append(povConstraint)
            }
            if !cone.block.isEmpty {
                userSections.append(cone.block)
            }
        }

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
            .system(systemParts.joined(separator: "\n\n")),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    /// 无工具路径下合并连续同角色非 system 消息，满足严格角色交替的兼容网关要求。
    private static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for msg in messages {
            if msg.role != "system",
               var last = result.last,
               last.role == msg.role,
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

}
