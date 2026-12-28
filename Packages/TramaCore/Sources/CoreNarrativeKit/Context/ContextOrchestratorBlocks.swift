import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 尾部正文的因果截断与活跃窗口切片。
public struct TailSlice: Sendable {
    public let causalPrefix: String
    public let causalCutoff: Int?
    public let tailText: String

    public init(causalPrefix: String, causalCutoff: Int?, tailText: String) {
        self.causalPrefix = causalPrefix
        self.causalCutoff = causalCutoff
        self.tailText = tailText
    }
}

/// 词法预检所需的场景与预算参数。
struct LexicalPrefetchRequest {
    let onStageEntityIDs: Set<String>
    let povCharacterID: String?
    let sceneBoundaryOffset: Int?
    let inputBudget: Int
    let enableTools: Bool
    let bm25Index: ManuscriptIndex.IncrementalBM25Index?
}

private struct ExcerptRecallQuery {
    let onStageNames: [String]
    let domainTerms: Set<String>
    let cleanInstruction: String
    let tailText: String
    let causalPrefix: String
    let causalCutoff: Int?
    let bm25Index: ManuscriptIndex.IncrementalBM25Index?
}

private struct ExcerptRecallLimits {
    let minOffset: Int
    let maxExcerpts: Int
    let recallBudget: Int
}

public extension ContextOrchestrator {

    /// 词法预检块首部的状态时序规则：早期细节回忆不得覆盖当前在场事实与关键事件。
    static let lexicalPrefetchPrecedenceRule = "以下早期片段与锚点仅作细节回忆；若与当前在场事实、关键事件或正文状态冲突，一律以当前最新状态为准。"

    static func buildFrozenSystemPrefix(
        globalPreset: String,
        aiFlavorRules: String,
        skills: [Skill],
        universes: [UniverseEntry],
        preservedStyle: StyleDistillation,
        alwaysOnLorePages: [EntityPage] = []
    ) -> String {
        let blocks = PromptComposer.tierZeroBlocks(
            globalPreset: globalPreset,
            skills: skills,
            aiFlavorRules: aiFlavorRules,
            universes: universes,
            imitationTemplate: preservedStyle.styleTemplate,
            alwaysOnLorePages: alwaysOnLorePages
        )
        return PromptComposer.systemPrompt(from: blocks)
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
    ) -> TailSlice {
        let nsManuscript = manuscript as NSString
        let causalPrefix: String
        let causalCutoff: Int?
        if let anchor = continuationAnchor, anchor >= 0, anchor <= nsManuscript.length {
            if anchor == 0 {
                causalPrefix = ""
                causalCutoff = 0
            } else {
                let sliced = UTF16Boundary.safePrefix(nsManuscript, upTo: anchor)
                causalPrefix = sliced.text
                causalCutoff = sliced.offset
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
                activeSceneText = UTF16Boundary.safeSuffix(nsPrefix, from: boundary).text
            }
        } else {
            activeSceneText = causalPrefix
        }
        let limit = max(1, tailCodePointLimitOverride ?? tailTier.rawValue)
        let tailText = activeSceneText.isEmpty ? "" : UTF16Boundary.codePointTail(activeSceneText, limit: limit)
        return TailSlice(
            causalPrefix: causalPrefix,
            causalCutoff: causalCutoff,
            tailText: tailText
        )
    }

    internal static func buildLexicalPrefetchSection(
        workspace: NarrativeState,
        state: NarrativeSnapshot,
        tailSlice: TailSlice,
        scanText: String,
        cleanInstruction: String,
        request: LexicalPrefetchRequest
    ) -> (section: String?, usedFallbackBM25: Bool) {
        let onStageNames = request.onStageEntityIDs.compactMap { state.entityPages[$0]?.name }
        let maxExcerpts = request.enableTools ? 1 : 2
        let maxAnchors = request.enableTools ? 3 : 4
        let recallBudget = request.enableTools
            ? min(220, max(120, request.inputBudget / 16))
            : min(480, max(180, request.inputBudget / 10))
        // 换场边界激活时仅允许检索本场起点的正文，避免前场高刺激原文回流（前情交由档案与摘要承接）。
        let minOffset: Int
        if let boundary = request.sceneBoundaryOffset, boundary > 0 {
            minOffset = tailSlice.causalCutoff.map { min(boundary, $0) } ?? boundary
        } else {
            minOffset = 0
        }

        let domainTerms = state.domainTerms()
        let povFilter = POVBlindSpotFilter(
            povCharacterID: request.povCharacterID,
            state: state
        )
        let query = ExcerptRecallQuery(
            onStageNames: onStageNames,
            domainTerms: domainTerms,
            cleanInstruction: cleanInstruction,
            tailText: tailSlice.tailText,
            causalPrefix: tailSlice.causalPrefix,
            causalCutoff: tailSlice.causalCutoff,
            bm25Index: request.bm25Index
        )
        let limits = ExcerptRecallLimits(
            minOffset: minOffset,
            maxExcerpts: maxExcerpts,
            recallBudget: recallBudget
        )
        let excerpts = recallFilteredExcerpts(
            query: query,
            limits: limits,
            povFilter: povFilter
        )
        let anchorHits = selectAnchorHits(
            anchorIndex: workspace.anchorIndex,
            anchorQuery: cleanInstruction.isEmpty ? scanText : cleanInstruction,
            cleanInstruction: cleanInstruction,
            onStageNames: onStageNames,
            tailText: tailSlice.tailText,
            causalCutoff: tailSlice.causalCutoff,
            minOffset: minOffset,
            maxAnchors: maxAnchors,
            povFilter: povFilter
        )

        let lines = renderLexicalPrefetchLines(
            excerpts: excerpts,
            anchorHits: anchorHits,
            state: state,
            onStageEntityIDs: request.onStageEntityIDs,
            povCharacterID: request.povCharacterID,
            cleanInstruction: cleanInstruction,
            tailText: tailSlice.tailText,
            domainTerms: domainTerms,
            enableTools: request.enableTools
        )
        guard !lines.isEmpty else { return (nil, false) }
        return (([lexicalPrefetchPrecedenceRule] + lines).joined(separator: "\n"), !request.enableTools)
    }

    private static func recallFilteredExcerpts(
        query: ExcerptRecallQuery,
        limits: ExcerptRecallLimits,
        povFilter: POVBlindSpotFilter
    ) -> [ManuscriptIndex.Excerpt] {
        let rawExcerpts: [ManuscriptIndex.Excerpt]
        if let bm25Index = query.bm25Index, bm25Index.cachedPageCount > 0 {
            rawExcerpts = bm25Index.recall(
                queryTerms: query.onStageNames,
                instructionText: query.cleanInstruction,
                domainTerms: query.domainTerms,
                causalLimit: query.causalCutoff,
                minUTF16Offset: limits.minOffset,
                excludeTrailingUTF16: (query.tailText as NSString).length,
                maxResults: limits.maxExcerpts,
                maxTokens: limits.recallBudget
            )
        } else if limits.minOffset > 0 {
            let prefixNS = query.causalPrefix as NSString
            guard limits.minOffset < prefixNS.length else { return [] }
            rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: UTF16Boundary.safeSuffix(prefixNS, from: limits.minOffset).text,
                activeWindowText: query.tailText,
                queryTerms: query.onStageNames,
                instructionText: query.cleanInstruction,
                domainTerms: query.domainTerms,
                causalLimit: nil,
                maxResults: limits.maxExcerpts,
                maxTokens: limits.recallBudget
            )
        } else {
            rawExcerpts = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: query.causalPrefix,
                activeWindowText: query.tailText,
                queryTerms: query.onStageNames,
                instructionText: query.cleanInstruction,
                domainTerms: query.domainTerms,
                causalLimit: query.causalCutoff,
                maxResults: limits.maxExcerpts,
                maxTokens: limits.recallBudget
            )
        }
        guard !povFilter.blindSpots.isEmpty else { return rawExcerpts }
        return rawExcerpts.filter { !povFilter.masks(text: $0.text) }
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
        povFilter: POVBlindSpotFilter
    ) -> [MechanicalAnchor] {
        let lowerAnchorQuery = anchorQuery.lowercased()
        let lowerInstruction = cleanInstruction.lowercased()
        let lowerOnStageNames = onStageNames.filter { !$0.isEmpty }.map { $0.lowercased() }
        let rawHits = anchorIndex
            .anchors(beforeUTF16: causalCutoff)
            .filter { anchor in
                if minOffset > 0, anchor.span.utf16Start < minOffset { return false }
                guard tailText.isEmpty || !tailText.contains(anchor.span.quote) else { return false }
                if povFilter.masks(text: anchor.surfaceText + " " + anchor.span.quote) {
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

    /// 构建当前视角的限知约束，置于尾部工作区以免破坏 Tier 0 缓存。角色具体盲区由 Query-Cone 人物行承载。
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
            "- 本段严格限定在「\(povPage.name)」的感知与认知范围内展开：只描写其所见、所闻、所感与内心活动；其他角色的内心仅通过外在神态、动作与言语呈现，场外事件仅在其获知时交代。",
        ].joined(separator: "\n")
    }

    /// 视角盲区过滤：按 POV 角色不知情的主题裁剪关联事件与伏笔，防止旁路泄密。
    static func povFilteredSnapshot(
        _ state: NarrativeSnapshot,
        povCharacterID: String?
    ) -> NarrativeSnapshot {
        let povFilter = POVBlindSpotFilter(povCharacterID: povCharacterID, state: state)
        guard !povFilter.blindSpots.isEmpty else { return state }

        var filtered = state
        filtered.episodicEvents = state.episodicEvents.filter { _, event in
            let combined = [
                event.title, event.arcTitle, event.scene,
                event.cause, event.development, event.outcome,
            ].joined(separator: " ")
            return !povFilter.masks(text: combined)
        }
        filtered.threads = state.threads.filter { _, thread in
            let combined = ([thread.goal, thread.activationCue] + thread.evidenceAnchors.map(\.quote))
                .joined(separator: " ")
            return !povFilter.masks(text: combined)
        }
        filtered.pyramid.volumeOneLiners = state.pyramid.volumeOneLiners.filter { !povFilter.masks(text: $0) }
        filtered.pyramid.closedPlotlines = state.pyramid.closedPlotlines.filter { !povFilter.masks(text: $0) }
        filtered.pyramid.recentSceneCards = state.pyramid.recentSceneCards.filter { !povFilter.masks(text: $0) }
        return filtered
    }
}
