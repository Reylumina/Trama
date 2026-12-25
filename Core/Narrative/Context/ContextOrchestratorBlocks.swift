import Foundation

extension ContextOrchestrator {

    static func buildFrozenSystemPrefix(
        globalPreset: String,
        aiFlavorRules: String,
        skills: [Skill],
        universes: [UniverseEntry],
        preservedStyle: StyleDistillation,
        alwaysOnLorePages: [EntityPage] = []
    ) -> String {
        var sections: [String] = []

        let preset = globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty {
            sections.append(preset)
        }

        for skill in skills {
            if let block = renderedSkillBlock(skill, hasGlobalPreset: !preset.isEmpty) {
                sections.append(block)
            }
        }

        let flavor = aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            sections.append(
                PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                    "aiFlavorRules": flavor,
                ])
            )
        }

        for universe in universes where universe.enabled {
            let cleanTitle = universe.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanBody = universe.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty || !cleanBody.isEmpty else { continue }
            sections.append(
                PromptLibrary.render(PromptLibrary.universeBlockTemplate, [
                    "宇宙名": cleanTitle.isEmpty ? "共享世界书" : cleanTitle,
                    "内容": cleanBody,
                ])
            )
        }

        let template = preservedStyle.styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !template.isEmpty {
            sections.append(
                PromptLibrary.render(PromptLibrary.imitationTemplateBlockTemplate, [
                    "仿写模板正文": template,
                ])
            )
        }

        let activeAlwaysLore = alwaysOnLorePages
            .filter { $0.enabled && $0.kind == .lore && $0.activationMode == .always }
            .sorted { lhs, rhs in
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }
        if !activeAlwaysLore.isEmpty {
            var loreLines = ["【常驻世界观】"]
            for page in activeAlwaysLore.prefix(24) {
                var loreParts: [String] = []
                let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanIdentity.isEmpty { loreParts.append("类别：\(cleanIdentity)") }
                let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanSummary.isEmpty { loreParts.append(cleanSummary) }
                if !page.hardBoundaries.isEmpty {
                    loreParts.append("规则：\(page.hardBoundaries.joined(separator: "；"))")
                }
                if loreParts.isEmpty {
                    loreLines.append("- \(page.name)")
                } else {
                    loreLines.append("- \(page.name)：" + loreParts.joined(separator: "｜"))
                }
            }
            sections.append(loreLines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }

    static func renderedSkillBlock(_ skill: Skill, hasGlobalPreset: Bool) -> String? {
        guard skill.enabled,
              !skill.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let content: String
        if hasGlobalPreset, skill.id == Skill.builtinFreeWritingAgent.id {
            content = skill.content.replacingOccurrences(
                of: "不输出没有帮助的固定流程或工作清单",
                with: "若全局预设规定了格式或流程，以全局预设为准"
            )
        } else {
            content = skill.content
        }
        return PromptLibrary.render(PromptLibrary.skillBlockTemplate, [
            "技能名": skill.name,
            "技能内容": content,
        ])
    }

    static func buildTailPresetReinforcement(globalPreset: String) -> String {
        let preset = globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preset.isEmpty, preset.count <= maxTailPresetReinforcementChars else {
            return ""
        }
        return "【本轮执行预设】\n" + preset
    }

    static func effectiveTailText(
        manuscript: String,
        continuationAnchor: Int?,
        sceneBoundaryOffset: Int? = nil,
        tailTier: ManuscriptTailTier,
        tailCodePointLimitOverride: Int? = nil
    ) -> (causalPrefix: String, causalCutoff: Int?, tailText: String) {
        let nsManuscript = manuscript as NSString
        let causalPrefix: String
        let causalCutoff: Int?
        if let anchor = continuationAnchor, anchor >= 0, anchor <= nsManuscript.length {
            if anchor == 0 {
                causalPrefix = ""
                causalCutoff = 0
            } else {
                let safeAnchor = anchor < nsManuscript.length
                    ? nsManuscript.rangeOfComposedCharacterSequence(at: anchor).location
                    : anchor
                causalPrefix = nsManuscript.substring(to: safeAnchor)
                causalCutoff = safeAnchor
            }
        } else {
            causalPrefix = manuscript
            causalCutoff = nil
        }
        let nsPrefix = causalPrefix as NSString
        let activeSceneText: String
        if let boundary = sceneBoundaryOffset, boundary > 0 {
            if boundary >= nsPrefix.length {
                activeSceneText = ""
            } else {
                let safeStart = nsPrefix.rangeOfComposedCharacterSequence(at: boundary).location
                activeSceneText = nsPrefix.substring(from: safeStart)
            }
        } else {
            activeSceneText = causalPrefix
        }
        let limit = max(1, tailCodePointLimitOverride ?? tailTier.rawValue)
        let tailText = activeSceneText.isEmpty ? "" : PromptComposer.codePointTail(activeSceneText, limit: limit)
        return (causalPrefix, causalCutoff, tailText)
    }

    struct LexicalPrefetchInput {
        let workspace: NarrativeState
        let state: NarrativeSnapshot
        let onStageEntityIDs: Set<String>
        let povCharacterID: String?
        let causalPrefix: String
        let tailText: String
        let scanText: String
        let cleanInstruction: String
        let causalCutoff: Int?
        let sceneBoundaryOffset: Int?
        let inputBudget: Int
        let enableTools: Bool
        let bm25Index: ManuscriptIndex.IncrementalBM25Index?
    }

    private struct ExcerptRecallOptions {
        let onStageNames: [String]
        let domainTerms: Set<String>
        let minOffset: Int
        let maxExcerpts: Int
        let recallBudget: Int
        let povBlindSpots: [EpistemicBelief]
    }

    static func buildLexicalPrefetchSection(
        _ input: LexicalPrefetchInput
    ) -> (section: String?, usedFallbackBM25: Bool) {
        let onStageNames = input.onStageEntityIDs.compactMap { input.state.entityPages[$0]?.name }
        let maxExcerpts = input.enableTools ? 1 : 2
        let maxAnchors = input.enableTools ? 3 : 4
        let recallBudget = input.enableTools
            ? min(220, max(120, input.inputBudget / 16))
            : min(480, max(180, input.inputBudget / 10))
        // 换场边界激活时仅允许检索本场起点的正文，避免前场高刺激原文回流（前情交由档案与摘要承接）。
        let minOffset: Int
        if let boundary = input.sceneBoundaryOffset, boundary > 0 {
            minOffset = input.causalCutoff.map { min(boundary, $0) } ?? boundary
        } else {
            minOffset = 0
        }

        let domainTerms = input.state.domainTerms()
        let povBlindSpots: [EpistemicBelief] = input.povCharacterID.map {
            input.state.beliefs(for: $0).filter { !$0.knowsSecret }
        } ?? []

        let excerpts = recallFilteredExcerpts(
            input,
            options: ExcerptRecallOptions(
                onStageNames: onStageNames,
                domainTerms: domainTerms,
                minOffset: minOffset,
                maxExcerpts: maxExcerpts,
                recallBudget: recallBudget,
                povBlindSpots: povBlindSpots
            )
        )
        let anchorHits = selectAnchorHits(
            anchorIndex: input.workspace.anchorIndex,
            anchorQuery: input.cleanInstruction.isEmpty ? input.scanText : input.cleanInstruction,
            cleanInstruction: input.cleanInstruction,
            onStageNames: onStageNames,
            tailText: input.tailText,
            causalCutoff: input.causalCutoff,
            minOffset: minOffset,
            maxAnchors: maxAnchors,
            povBlindSpots: povBlindSpots
        )

        let lines = renderLexicalPrefetchLines(
            excerpts: excerpts,
            anchorHits: anchorHits,
            state: input.state,
            onStageEntityIDs: input.onStageEntityIDs,
            povCharacterID: input.povCharacterID,
            cleanInstruction: input.cleanInstruction,
            tailText: input.tailText,
            domainTerms: domainTerms,
            enableTools: input.enableTools
        )
        guard !lines.isEmpty else { return (nil, false) }
        // 明确状态时序优先级：早期细节回忆不得覆盖当前在场事实与关键事件（抗状态漂移）。
        let precedenceRule = "以下早期片段与锚点仅作细节回忆；若与当前在场事实、关键事件或正文状态冲突，一律以当前最新状态为准。"
        return (([precedenceRule] + lines).joined(separator: "\n"), !input.enableTools)
    }

    private static func recallFilteredExcerpts(
        _ input: LexicalPrefetchInput,
        options: ExcerptRecallOptions
    ) -> [ManuscriptIndex.Excerpt] {
        let rawExcerpts: [ManuscriptIndex.Excerpt]
        if let bm25Index = input.bm25Index, bm25Index.cachedPageCount > 0 {
            rawExcerpts = bm25Index.recall(
                queryTerms: options.onStageNames,
                instructionText: input.cleanInstruction,
                domainTerms: options.domainTerms,
                causalLimit: input.causalCutoff,
                minUTF16Offset: options.minOffset,
                excludeTrailingUTF16: (input.tailText as NSString).length,
                maxResults: options.maxExcerpts,
                maxTokens: options.recallBudget
            )
        } else if options.minOffset > 0 {
            let prefixNS = input.causalPrefix as NSString
            guard options.minOffset < prefixNS.length else { return [] }
            let safeMinOffset = prefixNS.rangeOfComposedCharacterSequence(at: options.minOffset).location
            rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: prefixNS.substring(from: safeMinOffset),
                activeWindowText: input.tailText,
                queryTerms: options.onStageNames,
                instructionText: input.cleanInstruction,
                domainTerms: options.domainTerms,
                causalLimit: nil,
                maxResults: options.maxExcerpts,
                maxTokens: options.recallBudget
            )
        } else {
            rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: input.causalPrefix,
                activeWindowText: input.tailText,
                queryTerms: options.onStageNames,
                instructionText: input.cleanInstruction,
                domainTerms: options.domainTerms,
                causalLimit: input.causalCutoff,
                maxResults: options.maxExcerpts,
                maxTokens: options.recallBudget
            )
        }
        return options.povBlindSpots.isEmpty
            ? rawExcerpts
            : rawExcerpts.filter { !isTextMaskedByPOVBlindSpot($0.text, povBlindSpots: options.povBlindSpots) }
    }

    private static func selectAnchorHits(
        anchorIndex: AnchorIndex,
        anchorQuery: String,
        cleanInstruction: String,
        onStageNames: [String],
        tailText: String,
        causalCutoff: Int?,
        minOffset: Int,
        maxAnchors: Int,
        povBlindSpots: [EpistemicBelief]
    ) -> [MechanicalAnchor] {
        let lowerAnchorQuery = anchorQuery.lowercased()
        let lowerInstruction = cleanInstruction.lowercased()
        let lowerOnStageNames = onStageNames.filter { !$0.isEmpty }.map { $0.lowercased() }
        let rawHits = anchorIndex
            .anchors(beforeUTF16: causalCutoff)
            .filter { anchor in
                if minOffset > 0, anchor.span.utf16Start < minOffset { return false }
                guard tailText.isEmpty || !tailText.contains(anchor.span.quote) else { return false }
                if !povBlindSpots.isEmpty,
                   isTextMaskedByPOVBlindSpot(anchor.surfaceText + " " + anchor.span.quote, povBlindSpots: povBlindSpots) {
                    return false
                }
                let lowerSurface = anchor.surfaceText.lowercased()
                let lowerQuote = anchor.span.quote.lowercased()
                return lowerAnchorQuery.contains(lowerSurface)
                    || lowerOnStageNames.contains { lowerName in
                        lowerSurface.contains(lowerName) || lowerQuote.contains(lowerName)
                    }
            }
            .sorted { lhs, rhs in
                (
                    -anchorPriorityScore(lhs, lowerInstruction: lowerInstruction),
                    -lhs.span.utf16Start
                ) < (
                    -anchorPriorityScore(rhs, lowerInstruction: lowerInstruction),
                    -rhs.span.utf16Start
                )
            }

        var seenAnchorKeys = Set<String>()
        var anchorHits: [MechanicalAnchor] = []
        for hit in rawHits {
            let dedupKey = "\(hit.kind.rawValue)\u{1F}\(hit.surfaceText)\u{1F}\(hit.span.paragraphHash)"
            guard seenAnchorKeys.insert(dedupKey).inserted else { continue }
            anchorHits.append(hit)
            if anchorHits.count >= maxAnchors { break }
        }
        // 按正文时间顺序重排锚点，防止高分早段内容与后段发生时序倒错。
        return anchorHits.sorted { ($0.span.utf16Start, $0.id) < ($1.span.utf16Start, $1.id) }
    }

    private static func renderLexicalPrefetchLines(
        excerpts: [ManuscriptIndex.Excerpt],
        anchorHits: [MechanicalAnchor],
        state: NarrativeSnapshot,
        onStageEntityIDs: Set<String>,
        povCharacterID: String?,
        cleanInstruction: String,
        tailText: String,
        domainTerms: Set<String>,
        enableTools: Bool
    ) -> [String] {
        var lines: [String] = []
        if !excerpts.isEmpty {
            let header = enableTools
                ? "【高关联早期细节预检（需更多原文可调用 grep_manuscript / read_entity_page）】"
                : "【自动预检早期正文片段】"
            lines.append(header)
            lines.append(contentsOf: excerpts.map(\.text))
        }
        if !anchorHits.isEmpty {
            lines.append(enableTools ? "【高关联细节锚点】" : "【关联细节锚点】")
            lines.append(contentsOf: anchorHits.map { "- [\($0.kind.rawValue)] \($0.surfaceText)：\($0.span.quote)" })
        }
        if !enableTools {
            lines.append(
                contentsOf: buildStructuredBM25FPrefetchLines(
                    state: state,
                    onStageEntityIDs: onStageEntityIDs,
                    povCharacterID: povCharacterID,
                    cleanInstruction: cleanInstruction,
                    tailText: tailText,
                    domainTerms: domainTerms
                )
            )
        }
        return lines
    }

    private static func anchorPriorityScore(
        _ anchor: MechanicalAnchor,
        lowerInstruction: String
    ) -> Int {
        var score = 0
        if !lowerInstruction.isEmpty, lowerInstruction.contains(anchor.surfaceText.lowercased()) {
            score += 4
        }
        switch anchor.kind {
        case .artifactOrCount:
            score += 3
        case .timeMarker, .location:
            score += 2
        case .entityMention:
            score += 1
        }
        return score
    }

    /// 构建当前激活叙事视角的显式限知约束（置于尾部高注意力工作区，不破坏 Tier 0 静态前缀缓存；
    /// 角色具体盲区已由 Query-Cone 人物行承载，此处不重复展开）。
    static func buildPOVConstraintBlock(
        state: NarrativeSnapshot,
        povCharacterID: String?
    ) -> String? {
        guard let povCharacterID,
              let povPage = state.entityPages[povCharacterID],
              povPage.enabled
        else {
            return nil
        }

        return [
            "【当前叙事视角（POV：\(povPage.name)）】",
            "- 本段严格以「\(povPage.name)」的限知视角展开描写：只写其所见、所闻、所感与内心活动，不得直接描写其他角色未外露的内心独白，也不得越过其感知范围交代不在场发生的客观事件。",
        ].joined(separator: "\n")
    }

    /// 视角盲区过滤：当前存在 POV 视角且该角色在特定主题上不知情时，
    /// 同步裁剪关联该秘密主题的历史事件与待推进伏笔，避免全知事件/伏笔旁路泄密。
    static func povFilteredSnapshot(
        _ state: NarrativeSnapshot,
        povCharacterID: String?
    ) -> NarrativeSnapshot {
        guard let povCharacterID else { return state }
        let povBlindSpots = state.beliefs(for: povCharacterID).filter { !$0.knowsSecret }
        guard !povBlindSpots.isEmpty else { return state }

        var filtered = state
        filtered.episodicEvents = state.episodicEvents.filter { _, event in
            let combined = [
                event.title, event.arcTitle, event.scene,
                event.cause, event.development, event.outcome,
            ].joined(separator: " ")
            return !isTextMaskedByPOVBlindSpot(combined, povBlindSpots: povBlindSpots)
        }
        filtered.threads = state.threads.filter { _, thread in
            let combined = ([thread.goal, thread.activationCue] + thread.evidenceAnchors.map(\.quote))
                .joined(separator: " ")
            return !isTextMaskedByPOVBlindSpot(combined, povBlindSpots: povBlindSpots)
        }
        return filtered
    }

    private static func isTextMaskedByPOVBlindSpot(
        _ text: String,
        povBlindSpots: [EpistemicBelief]
    ) -> Bool {
        guard !text.isEmpty, !povBlindSpots.isEmpty else { return false }
        let lowerText = text.lowercased()
        return povBlindSpots.contains { belief in
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            return lowerText.contains(topic.lowercased())
        }
    }
}
