import Foundation

extension ContextOrchestrator {

    /// 裁剪并汇总当前场景相关实体、POV 安全私有认知、伏笔、因果祖先脉络与近期场拍，供尾部动态上下文使用。
    static func buildQueryConeBlock(
        state: NarrativeSnapshot,
        scanText: String,
        povCharacterID: String? = nil,
        causalAncestors: [String] = [],
        plannedBeat: String? = nil,
        includeInternalID: Bool = true,
        includePlannedBeat: Bool = true
    ) -> (block: String, onStageEntityIDs: Set<String>) {
        let tier2Candidates = state.entityPages.values
            .filter { $0.enabled && !($0.kind == .lore && $0.activationMode == .always) }
            .sorted { lhs, rhs in
                if lhs.kind.rawValue != rhs.kind.rawValue {
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
                if lhs.name != rhs.name { return lhs.name < rhs.name }
                return lhs.id < rhs.id
            }

        var selectedPages: [EntityPage] = []
        var onStageIDs = Set<String>()

        for page in tier2Candidates {
            let matchesScan = !scanText.isEmpty && (
                scanText.localizedCaseInsensitiveContains(page.name)
                    || page.aliases.contains { !$0.isEmpty && scanText.localizedCaseInsensitiveContains($0) }
                    || page.triggerKeywords.contains { !$0.isEmpty && scanText.localizedCaseInsensitiveContains($0) }
            )
            let isPOV = povCharacterID != nil && page.id == povCharacterID
            if matchesScan || isPOV {
                selectedPages.append(page)
                onStageIDs.insert(page.id)
            }
        }

        // 无显式命中时，仅在角色总量极小（不超过 3 人）时默认全部带入，避免大量离场角色稀释注意力。
        if selectedPages.isEmpty {
            let characters = tier2Candidates.filter { $0.kind == .character }
            if characters.count <= 3 {
                selectedPages = characters
                onStageIDs = Set(characters.map(\.id))
            }
        }

        var parts: [String] = []

        let kindSections: [(EntityKind, String)] = [
            (.character, "【当前在场人物与认知边界】"),
            (.location, "【当前地点】"),
            (.artifact, "【当前物件】"),
            (.lore, "【相关世界观】"),
        ]
        for (kind, headerTitle) in kindSections {
            let group = selectedPages.filter { $0.kind == kind }
            guard !group.isEmpty else { continue }
            var lines = [headerTitle]
            for page in group {
                lines.append(
                    formatQueryConePageLine(
                        for: page,
                        state: state,
                        povCharacterID: povCharacterID,
                        includeInternalID: includeInternalID
                    )
                )
            }
            parts.append(lines.joined(separator: "\n"))
        }

        let scoredReadyThreads = state.threads.values
            .filter { $0.state == .ready || ($0.state == .enacted && $0.recurrence == .recurring) }
            .map { thread in
                (
                    thread: thread,
                    score: threadSceneRelevanceScore(thread, onStageIDs: onStageIDs, scanText: scanText)
                )
            }
            .sorted { lhs, rhs in
                let leftMatched = lhs.score > 0
                let rightMatched = rhs.score > 0
                if leftMatched != rightMatched { return leftMatched }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.thread.state != rhs.thread.state { return lhs.thread.state == .ready }
                if lhs.thread.updatedAt != rhs.thread.updatedAt { return lhs.thread.updatedAt > rhs.thread.updatedAt }
                return lhs.thread.id < rhs.thread.id
            }
        let sceneMatchedReady = scoredReadyThreads.filter { $0.score > 0 }.map(\.thread)
        let selectedReadyThreads = sceneMatchedReady.isEmpty
            ? Array(scoredReadyThreads.prefix(2).map(\.thread))
            : Array(sceneMatchedReady.prefix(3))

        let selectedPendingThreads = state.threads.values
            .filter { $0.state == .pending && threadActivationCueMatches($0, scanText: scanText) }
            .map { thread in
                (
                    thread: thread,
                    score: threadSceneRelevanceScore(thread, onStageIDs: onStageIDs, scanText: scanText)
                )
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.thread.updatedAt != rhs.thread.updatedAt { return lhs.thread.updatedAt > rhs.thread.updatedAt }
                return lhs.thread.id < rhs.thread.id
            }
            .prefix(2)
            .map(\.thread)

        let oneHopOffStagePages = collectOneHopRelatedOffStagePages(
            selectedPages: selectedPages,
            onStageIDs: onStageIDs,
            enabledPages: tier2Candidates,
            readyThreads: selectedReadyThreads + selectedPendingThreads,
            state: state
        )
        if !oneHopOffStagePages.isEmpty {
            let oneHopPOVBlindSpots: [EpistemicBelief] = povCharacterID.map { povID in
                state.beliefs(for: povID).filter { !$0.knowsSecret }
            } ?? []
            var relatedLines = ["【关联离场实体（一跳）】"]
            for page in oneHopOffStagePages {
                var briefParts: [String] = []
                let summaryRaw = [page.summary, page.identity]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                if let summaryRaw {
                    let clipped = summaryRaw.count > 60 ? String(summaryRaw.prefix(60)) + "…" : summaryRaw
                    briefParts.append("简述：\(clipped)")
                }
                let visibleFacts = state.facts(for: page.id).filter { fact in
                    oneHopPOVBlindSpots.isEmpty
                        || !isFactMaskedByPOVBlindSpot(fact, page: page, povBlindSpots: oneHopPOVBlindSpots)
                }
                for fact in visibleFacts.prefix(2) {
                    let label = localizedFactAttribute(fact.attribute)
                    briefParts.append("\(label)：\(fact.value)")
                }
                let header = includeInternalID
                    ? "- \(page.name)（\(page.kind.rawValue)/\(page.id)）"
                    : "- \(page.name)"
                if briefParts.isEmpty {
                    relatedLines.append(header)
                } else {
                    relatedLines.append("\(header)：" + briefParts.joined(separator: "｜"))
                }
            }
            parts.append(relatedLines.joined(separator: "\n"))
        }

        if !selectedReadyThreads.isEmpty {
            var threadLines = ["【条件已就绪待推进伏笔】"]
            for thread in selectedReadyThreads {
                threadLines.append(formattedThreadContextLine(thread))
            }
            parts.append(threadLines.joined(separator: "\n"))
        }

        if !selectedPendingThreads.isEmpty {
            var pendingLines = ["【当前场景关联潜伏伏笔（可自然呼应，不必强行收线）】"]
            for thread in selectedPendingThreads {
                pendingLines.append(formattedThreadContextLine(thread))
            }
            parts.append(pendingLines.joined(separator: "\n"))
        }

        if !causalAncestors.isEmpty {
            parts.append("【当前情节因果脉络】\n" + causalAncestors.map { "- \($0)" }.joined(separator: "\n"))
        }

        if includePlannedBeat,
           let cleanBeat = plannedBeat?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cleanBeat.isEmpty {
            parts.append("【本幕待写目标】\n- \(cleanBeat)")
        }

        let closedPlotlines = state.pyramid.closedPlotlines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(5)
        if !closedPlotlines.isEmpty {
            parts.append("【近期阶段/章节摘要】\n" + closedPlotlines.map { "- \($0)" }.joined(separator: "\n"))
        }

        let recentCards = deduplicatedRecentSceneCards(
            state.pyramid.recentSceneCards.suffix(3),
            excludingCausalAncestors: causalAncestors
        )
        if !recentCards.isEmpty {
            parts.append("【近期场拍卡】\n" + recentCards.map { "- \($0)" }.joined(separator: "\n"))
        }

        if let eventsBlock = buildEpisodicEventsBlock(
            state: state,
            onStageIDs: onStageIDs,
            scanText: scanText
        ) {
            parts.append(eventsBlock)
        }

        return (parts.joined(separator: "\n\n"), onStageIDs)
    }

    private static func deduplicatedRecentSceneCards<S: Sequence>(
        _ cards: S,
        excludingCausalAncestors causalAncestors: [String]
    ) -> [String] where S.Element == String {
        let ancestorKeys = causalAncestors.map(plotSummaryComparisonKey).filter { !$0.isEmpty }
        var seen = Set<String>()
        var result: [String] = []
        for raw in cards {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = plotSummaryComparisonKey(trimmed)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            let coveredByAncestor = ancestorKeys.contains { anc in
                anc == key || (key.count >= 4 && anc.contains(key)) || (anc.count >= 4 && key.contains(anc))
            }
            guard !coveredByAncestor else { continue }
            result.append(trimmed)
        }
        return result
    }

    private static func plotSummaryComparisonKey(_ text: String) -> String {
        let strippedBranch: String
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            strippedBranch = String(text[text.index(after: close)...])
        } else {
            strippedBranch = text
        }
        return EntityResolver.normalizeName(strippedBranch)
    }

    static func formatQueryConePageLine(
        for page: EntityPage,
        state: NarrativeSnapshot,
        povCharacterID: String?,
        includeInternalID: Bool
    ) -> String {
        let identityLabel: String
        let summaryLabel: String?
        let boundaryLabel: String
        switch page.kind {
        case .character:
            identityLabel = "身份"
            summaryLabel = "性格与背景"
            boundaryLabel = "底线"
        case .location:
            identityLabel = "定位"
            summaryLabel = "布局与氛围"
            boundaryLabel = "空间限制"
        case .artifact:
            identityLabel = "归属"
            summaryLabel = "用途与状态"
            boundaryLabel = "代价与限制"
        case .lore:
            identityLabel = "类别"
            summaryLabel = "说明"
            boundaryLabel = "规则与例外"
        }

        var detailParts: [String] = []
        let cleanIdentity = compactEntitySnippet(page.identity, maxLength: 120)
        if !cleanIdentity.isEmpty {
            detailParts.append("\(identityLabel)：\(cleanIdentity)")
        }
        if let summaryLabel {
            let cleanSummary = compactEntitySnippet(page.summary, maxLength: 220)
            if !cleanSummary.isEmpty, cleanSummary != cleanIdentity {
                detailParts.append("\(summaryLabel)：\(cleanSummary)")
            }
        }
        if page.kind == .character {
            let cleanVoice = compactEntitySnippet(page.voiceProfile, maxLength: 100)
            if !cleanVoice.isEmpty {
                detailParts.append("声线：\(cleanVoice)")
            }
        }
        if !page.hardBoundaries.isEmpty {
            detailParts.append("\(boundaryLabel)：\(page.hardBoundaries.joined(separator: "；"))")
        }
        let povBlindSpots: [EpistemicBelief]
        if let povCharacterID {
            povBlindSpots = state.beliefs(for: povCharacterID).filter { !$0.knowsSecret }
        } else {
            povBlindSpots = []
        }
        for fact in state.facts(for: page.id) {
            if !povBlindSpots.isEmpty,
               isFactMaskedByPOVBlindSpot(fact, page: page, povBlindSpots: povBlindSpots) {
                continue
            }
            let attrLabel = localizedFactAttribute(fact.attribute)
            detailParts.append("\(attrLabel)：\(fact.value)")
        }
        if page.kind == .character {
            // POV 隔离：指定视角角色时屏蔽其他角色未公开的秘密认知；盲区优先，单角色最多保留 3 条。
            let visibleBeliefs = state.beliefs(for: page.id)
                .filter { belief in
                    guard let povCharacterID else { return true }
                    return page.id == povCharacterID || !belief.knowsSecret
                }
                .sorted { lhs, rhs in
                    if lhs.knowsSecret != rhs.knowsSecret { return !lhs.knowsSecret }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
                .prefix(3)
            for belief in visibleBeliefs {
                let prefix = belief.knowsSecret ? "已知[\(belief.topic)]" : "盲区/误认为[\(belief.topic)]"
                detailParts.append("\(prefix)：\(belief.believedTruth)")
            }
        }

        let povTag = (povCharacterID != nil && page.id == povCharacterID) ? "（当前视角）" : ""
        let header = includeInternalID
            ? "- \(page.name)\(povTag)（\(page.kind.rawValue)/\(page.id)）"
            : "- \(page.name)\(povTag)"
        return detailParts.isEmpty ? header : "\(header)：" + detailParts.joined(separator: "｜")
    }

    private static func compactEntitySnippet(_ raw: String, maxLength: Int) -> String {
        let sentences = EntityResolver.splitSentences(raw)
        let joined = sentences.joined(separator: " ")
        guard !joined.isEmpty else { return "" }
        guard joined.count > maxLength, maxLength > 24 else { return joined }

        if sentences.count >= 2 {
            let first = sentences[0]
            var keptTail: [String] = []
            var tailCost = 0
            // 优先保住完整首句（核心定位）与末尾最新完整句，不从半句话中间硬截。
            for sentence in sentences.dropFirst().reversed() {
                let extra = keptTail.isEmpty ? sentence.count : (sentence.count + 1)
                if !keptTail.isEmpty && first.count + 1 + tailCost + extra > maxLength {
                    break
                }
                keptTail.append(sentence)
                tailCost += extra
            }
            let tailText = keptTail.reversed().joined(separator: " ")
            if first.count + 1 + tailText.count <= maxLength {
                return keptTail.count == sentences.count - 1
                    ? "\(first) \(tailText)"
                    : "\(first)…\(tailText)"
            }
            // 若首句过长导致与最新完整句超预算，优先保留完整最新句并按预算裁剪首句前缀。
            if let latest = sentences.last, latest.count + 4 < maxLength {
                let headBudget = max(10, maxLength - latest.count - 1)
                return String(first.prefix(headBudget)) + "…" + latest
            }
        }
        return String(joined.prefix(maxLength)) + "…"
    }

    static func localizedFactAttribute(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("relation:") {
            let target = String(trimmed.dropFirst("relation:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return target.isEmpty ? "关系" : "与\(target)关系"
        }
        if lower.hasPrefix("possession:") {
            let target = String(trimmed.dropFirst("possession:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return target.isEmpty ? "持有" : "持有·\(target)"
        }
        if lower.hasPrefix("condition:") {
            let target = String(trimmed.dropFirst("condition:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return target.isEmpty ? "状态" : "状态·\(target)"
        }
        switch lower {
        case "location": return "位置"
        case "possession": return "持有"
        case "condition": return "状态"
        case "goal": return "目标"
        case "status": return "现状"
        case "relation": return "关系"
        case "layout": return "格局"
        case "atmosphere": return "氛围"
        case "access": return "准入"
        case "owner": return "归属"
        case "capability": return "用途"
        case "cost": return "代价"
        case "rule": return "规则"
        case "faction": return "势力"
        case "history": return "历史"
        case "exception": return "例外"
        default: return trimmed
        }
    }

    /// 若当前处于某角色的 POV 视角且该角色在特定主题上处于盲区/误认（`!knowsSecret`），
    /// 必须在送入模型前硬裁剪对应的全知客观事实，避免提示词泄密引发“知识的诅咒”。
    static func isFactMaskedByPOVBlindSpot(
        _ fact: WorldFactEvent,
        page: EntityPage,
        povBlindSpots: [EpistemicBelief]
    ) -> Bool {
        let rawAttr = fact.attribute.trimmingCharacters(in: .whitespacesAndNewlines)
        let localizedAttr = localizedFactAttribute(rawAttr)
        let attrBody: String
        if let colonRange = rawAttr.range(of: ":") {
            attrBody = String(rawAttr[colonRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            attrBody = rawAttr
        }
        let pageName = page.name.trimmingCharacters(in: .whitespacesAndNewlines)

        return povBlindSpots.contains { belief in
            if belief.slotKey == fact.slotKey {
                return true
            }
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            let sameSubject = belief.characterID == fact.entityID
                || (!pageName.isEmpty && topic.localizedCaseInsensitiveContains(pageName))
            guard sameSubject else { return false }

            return rawAttr.localizedCaseInsensitiveContains(topic)
                || localizedAttr.localizedCaseInsensitiveContains(topic)
                || (localizedAttr.count >= 2 && topic.localizedCaseInsensitiveContains(localizedAttr))
                || (!attrBody.isEmpty && attrBody.localizedCaseInsensitiveContains(topic))
                || (attrBody.count >= 2 && topic.localizedCaseInsensitiveContains(attrBody))
                || fact.value.localizedCaseInsensitiveContains(topic)
        }
    }

    /// 从已选伏笔的关联实体及在场实体的关系事实出发，做纯符号一跳扩展，补全最多 2 个离场关键实体。
    private static func collectOneHopRelatedOffStagePages(
        selectedPages: [EntityPage],
        onStageIDs: Set<String>,
        enabledPages: [EntityPage],
        readyThreads: [ProspectiveThread],
        state: NarrativeSnapshot,
        limit: Int = 2
    ) -> [EntityPage] {
        guard limit > 0 else { return [] }
        let offStagePages = enabledPages.filter { !onStageIDs.contains($0.id) }
        guard !offStagePages.isEmpty else { return [] }

        var matchedIDs = Set<String>()

        for thread in readyThreads {
            for entityID in thread.relatedEntityIDs where !onStageIDs.contains(entityID) {
                matchedIDs.insert(entityID)
            }
        }

        let relationValues: [String] = selectedPages.flatMap { page in
            state.facts(for: page.id).compactMap { fact -> String? in
                if fact.attribute == WorldFactEvent.StandardAttribute.relation || fact.attribute == "关系" {
                    return fact.value
                }
                if fact.attribute.hasPrefix("relation:") {
                    let target = String(fact.attribute.dropFirst("relation:".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return target.isEmpty ? fact.value : "\(target) \(fact.value)"
                }
                return nil
            }
        }
        if !relationValues.isEmpty {
            for candidate in offStagePages {
                let name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let aliases = candidate.aliases
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count >= 2 }
                let hit = relationValues.contains { value in
                    if !name.isEmpty {
                        if value == name { return true }
                        if name.count >= 2 && value.localizedCaseInsensitiveContains(name) {
                            return true
                        }
                    }
                    return aliases.contains { value.localizedCaseInsensitiveContains($0) }
                }
                if hit {
                    matchedIDs.insert(candidate.id)
                }
            }
        }

        guard !matchedIDs.isEmpty else { return [] }
        return Array(offStagePages.filter { matchedIDs.contains($0.id) }.prefix(limit))
    }

    private static func threadActivationCueMatches(
        _ thread: ProspectiveThread,
        scanText: String
    ) -> Bool {
        let cleanCue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scanText.isEmpty, !cleanCue.isEmpty else { return false }
        let delimiters = CharacterSet(charactersIn: "，。、；;！？!?,.\n\t：:")
            .union(.whitespaces)
        let tokens = cleanCue.components(separatedBy: delimiters)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
        return (cleanCue.count >= 2 && scanText.localizedCaseInsensitiveContains(cleanCue))
            || tokens.contains { scanText.localizedCaseInsensitiveContains($0) }
    }

    private static func threadSceneRelevanceScore(
        _ thread: ProspectiveThread,
        onStageIDs: Set<String>,
        scanText: String
    ) -> Int {
        var score = 0
        if thread.relatedEntityIDs.contains(where: { onStageIDs.contains($0) }) {
            score += 3
        }
        if threadActivationCueMatches(thread, scanText: scanText) {
            score += 2
        }
        return score
    }

    private static func formattedThreadContextLine(_ thread: ProspectiveThread) -> String {
        var suffixParts: [String] = []
        let cue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cue.isEmpty {
            suffixParts.append("触发线索：\(cue)")
        }
        if let quoteRaw = thread.evidenceAnchors.last?.quote.trimmingCharacters(in: .whitespacesAndNewlines),
           !quoteRaw.isEmpty {
            let clipped = quoteRaw.count > 40 ? String(quoteRaw.prefix(40)) + "…" : quoteRaw
            suffixParts.append("埋设依据：\(clipped)")
        }
        if suffixParts.isEmpty {
            return "- [\(thread.id)] \(thread.goal)"
        }
        return "- [\(thread.id)] \(thread.goal)（" + suffixParts.joined(separator: "；") + "）"
    }

    private static func buildEpisodicEventsBlock(
        state: NarrativeSnapshot,
        onStageIDs: Set<String>,
        scanText: String
    ) -> String? {
        guard !state.episodicEvents.isEmpty else { return nil }
        let scored = state.episodicEvents.values
            .map { event -> (event: EpisodicEvent, score: Int) in
                var score = event.status == .ongoing ? 1 : 0
                let participantHits = event.participantEntityIDs.filter { onStageIDs.contains($0) }.count
                score += participantHits * 3
                if !scanText.isEmpty {
                    let tokens = [event.title, event.scene, event.arcTitle]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { $0.count >= 2 }
                    if tokens.contains(where: { scanText.localizedCaseInsensitiveContains($0) }) {
                        score += 2
                    }
                }
                return (event, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.event.status != rhs.event.status { return lhs.event.status == .ongoing }
                if lhs.event.updatedAt != rhs.event.updatedAt { return lhs.event.updatedAt > rhs.event.updatedAt }
                return lhs.event.id < rhs.event.id
            }

        let sceneMatched = Array(scored.filter { $0.score > 1 }.prefix(6).map(\.event))
        let chosenRaw: [EpisodicEvent]
        if !sceneMatched.isEmpty {
            chosenRaw = sceneMatched
        } else {
            chosenRaw = Array(scored.filter { $0.event.status == .ongoing }.prefix(4).map(\.event))
        }
        guard !chosenRaw.isEmpty else { return nil }
        let chosen = chosenRaw.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.id < rhs.id
        }
        return "【相关关键事件】\n" + chosen.map { "- \($0.formattedSummaryLine)" }.joined(separator: "\n")
    }
}
