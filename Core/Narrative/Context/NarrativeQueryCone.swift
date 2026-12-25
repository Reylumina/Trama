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
            .sorted { ($0.kind.rawValue, $0.name, $0.id) < ($1.kind.rawValue, $1.name, $1.id) }

        let lowerScan = scanText.lowercased()
        let (selectedPages, onStageIDs) = selectOnStagePages(
            from: tier2Candidates,
            lowerScan: lowerScan,
            povCharacterID: povCharacterID
        )

        var parts = renderEntitySections(
            selectedPages: selectedPages,
            state: state,
            povCharacterID: povCharacterID,
            includeInternalID: includeInternalID
        )

        let (selectedReadyThreads, selectedPendingThreads) = selectSceneThreads(
            state: state,
            onStageIDs: onStageIDs,
            lowerScan: lowerScan
        )

        if let oneHopSection = renderOneHopOffStageSection(
            selectedPages: selectedPages,
            onStageIDs: onStageIDs,
            enabledPages: tier2Candidates,
            readyThreads: selectedReadyThreads + selectedPendingThreads,
            state: state,
            povCharacterID: povCharacterID,
            includeInternalID: includeInternalID
        ) {
            parts.append(oneHopSection)
        }

        if !selectedReadyThreads.isEmpty {
            parts.append((["【条件已就绪待推进伏笔】"] + selectedReadyThreads.map(formattedThreadContextLine)).joined(separator: "\n"))
        }
        if !selectedPendingThreads.isEmpty {
            parts.append((["【当前场景关联潜伏伏笔（可自然呼应，不必强行收线）】"] + selectedPendingThreads.map(formattedThreadContextLine)).joined(separator: "\n"))
        }

        parts.append(
            contentsOf: renderSummaryTailSections(
                state: state,
                onStageIDs: onStageIDs,
                lowerScan: lowerScan,
                causalAncestors: causalAncestors,
                plannedBeat: plannedBeat,
                includePlannedBeat: includePlannedBeat
            )
        )

        return (parts.joined(separator: "\n\n"), onStageIDs)
    }

    private static func selectOnStagePages(
        from tier2Candidates: [EntityPage],
        lowerScan: String,
        povCharacterID: String?
    ) -> (pages: [EntityPage], ids: Set<String>) {
        let selected = tier2Candidates.filter { page in
            let matchesScan = !lowerScan.isEmpty && (
                lowerScan.contains(page.name.lowercased())
                    || page.aliases.contains { !$0.isEmpty && lowerScan.contains($0.lowercased()) }
                    || page.triggerKeywords.contains { !$0.isEmpty && lowerScan.contains($0.lowercased()) }
            )
            let isPOV = povCharacterID != nil && page.id == povCharacterID
            return matchesScan || isPOV
        }
        if !selected.isEmpty {
            return (selected, Set(selected.map(\.id)))
        }
        // 无显式命中时，仅在角色总量极小（不超过 3 人）时默认全部带入，避免大量离场角色稀释注意力。
        let characters = tier2Candidates.filter { $0.kind == .character }
        guard characters.count <= 3 else { return ([], []) }
        return (characters, Set(characters.map(\.id)))
    }

    private static func renderEntitySections(
        selectedPages: [EntityPage],
        state: NarrativeSnapshot,
        povCharacterID: String?,
        includeInternalID: Bool
    ) -> [String] {
        let kindSections: [(EntityKind, String)] = [
            (.character, "【当前在场人物与认知边界】"),
            (.location, "【当前地点】"),
            (.artifact, "【当前物件】"),
            (.lore, "【相关世界观】"),
        ]
        return kindSections.compactMap { kind, headerTitle in
            let group = selectedPages.filter { $0.kind == kind }
            guard !group.isEmpty else { return nil }
            let lines = group.map {
                formatQueryConePageLine(
                    for: $0,
                    state: state,
                    povCharacterID: povCharacterID,
                    includeInternalID: includeInternalID
                )
            }
            return ([headerTitle] + lines).joined(separator: "\n")
        }
    }

    private static func selectSceneThreads(
        state: NarrativeSnapshot,
        onStageIDs: Set<String>,
        lowerScan: String
    ) -> (ready: [ProspectiveThread], pending: [ProspectiveThread]) {
        let scoredReadyThreads = state.threads.values
            .filter { $0.state == .ready || ($0.state == .enacted && $0.recurrence == .recurring) }
            .map { (thread: $0, score: threadSceneRelevanceScore($0, onStageIDs: onStageIDs, lowerScan: lowerScan)) }
            .sorted { lhs, rhs in
                (
                    lhs.score > 0 ? 0 : 1,
                    -lhs.score,
                    lhs.thread.state == .ready ? 0 : 1,
                    -lhs.thread.updatedAt.timeIntervalSinceReferenceDate,
                    lhs.thread.id
                ) < (
                    rhs.score > 0 ? 0 : 1,
                    -rhs.score,
                    rhs.thread.state == .ready ? 0 : 1,
                    -rhs.thread.updatedAt.timeIntervalSinceReferenceDate,
                    rhs.thread.id
                )
            }
        let sceneMatchedReady = scoredReadyThreads.filter { $0.score > 0 }.map(\.thread)
        let selectedReadyThreads = sceneMatchedReady.isEmpty
            ? Array(scoredReadyThreads.prefix(2).map(\.thread))
            : Array(sceneMatchedReady.prefix(3))

        let selectedPendingThreads = state.threads.values
            .filter { $0.state == .pending && threadActivationCueMatches($0, lowerScan: lowerScan) }
            .map { (thread: $0, score: threadSceneRelevanceScore($0, onStageIDs: onStageIDs, lowerScan: lowerScan)) }
            .sorted { lhs, rhs in
                (-lhs.score, -lhs.thread.updatedAt.timeIntervalSinceReferenceDate, lhs.thread.id)
                    < (-rhs.score, -rhs.thread.updatedAt.timeIntervalSinceReferenceDate, rhs.thread.id)
            }
            .prefix(2)
            .map(\.thread)

        return (selectedReadyThreads, selectedPendingThreads)
    }

    private static func renderOneHopOffStageSection(
        selectedPages: [EntityPage],
        onStageIDs: Set<String>,
        enabledPages: [EntityPage],
        readyThreads: [ProspectiveThread],
        state: NarrativeSnapshot,
        povCharacterID: String?,
        includeInternalID: Bool
    ) -> String? {
        let oneHopOffStagePages = collectOneHopRelatedOffStagePages(
            selectedPages: selectedPages,
            onStageIDs: onStageIDs,
            enabledPages: enabledPages,
            readyThreads: readyThreads,
            state: state
        )
        guard !oneHopOffStagePages.isEmpty else { return nil }

        let oneHopPOVBlindSpots: [EpistemicBelief] = povCharacterID.map { povID in
            state.beliefs(for: povID).filter { !$0.knowsSecret }
        } ?? []

        let lines = oneHopOffStagePages.map { page -> String in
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
                briefParts.append("\(localizedFactAttribute(fact.attribute))：\(fact.value)")
            }
            let header = includeInternalID
                ? "- \(page.name)（\(page.kind.rawValue)/\(page.id)）"
                : "- \(page.name)"
            return briefParts.isEmpty ? header : "\(header)：" + briefParts.joined(separator: "｜")
        }
        return (["【关联离场实体（一跳）】"] + lines).joined(separator: "\n")
    }

    private static func renderSummaryTailSections(
        state: NarrativeSnapshot,
        onStageIDs: Set<String>,
        lowerScan: String,
        causalAncestors: [String],
        plannedBeat: String?,
        includePlannedBeat: Bool
    ) -> [String] {
        var parts: [String] = []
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
            lowerScan: lowerScan
        ) {
            parts.append(eventsBlock)
        }
        return parts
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

        let lowerRawAttr = rawAttr.lowercased()
        let lowerLocalizedAttr = localizedAttr.lowercased()
        let lowerAttrBody = attrBody.lowercased()
        let lowerValue = fact.value.lowercased()
        let lowerPageName = pageName.lowercased()

        return povBlindSpots.contains { belief in
            if belief.slotKey == fact.slotKey {
                return true
            }
            let topic = belief.topic.trimmingCharacters(in: .whitespacesAndNewlines)
            guard topic.count >= 2 else { return false }
            let lowerTopic = topic.lowercased()
            let sameSubject = belief.characterID == fact.entityID
                || (!lowerPageName.isEmpty && lowerTopic.contains(lowerPageName))
            guard sameSubject else { return false }

            return lowerRawAttr.contains(lowerTopic)
                || lowerLocalizedAttr.contains(lowerTopic)
                || (localizedAttr.count >= 2 && lowerTopic.contains(lowerLocalizedAttr))
                || (!lowerAttrBody.isEmpty && lowerAttrBody.contains(lowerTopic))
                || (attrBody.count >= 2 && lowerTopic.contains(lowerAttrBody))
                || lowerValue.contains(lowerTopic)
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
            for candidate in offStagePages where offStageEntityMatchesRelationValues(candidate, in: relationValues) {
                matchedIDs.insert(candidate.id)
            }
        }

        guard !matchedIDs.isEmpty else { return [] }
        return Array(offStagePages.filter { matchedIDs.contains($0.id) }.prefix(limit))
    }

    private static func offStageEntityMatchesRelationValues(
        _ candidate: EntityPage,
        in relationValues: [String]
    ) -> Bool {
        let name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = name.lowercased()
        let lowerAliases = candidate.aliases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
            .map { $0.lowercased() }
        return relationValues.contains { value in
            let lowerValue = value.lowercased()
            if !lowerName.isEmpty && (value == name || (name.count >= 2 && lowerValue.contains(lowerName))) {
                return true
            }
            return lowerAliases.contains { lowerValue.contains($0) }
        }
    }

    private static func threadActivationCueMatches(
        _ thread: ProspectiveThread,
        lowerScan: String
    ) -> Bool {
        let cleanCue = thread.activationCue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lowerScan.isEmpty, !cleanCue.isEmpty else { return false }
        let delimiters = CharacterSet(charactersIn: "，。、；;！？!?,.\n\t：:")
            .union(.whitespaces)
        let tokens = cleanCue.components(separatedBy: delimiters)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }
        return (cleanCue.count >= 2 && lowerScan.contains(cleanCue.lowercased()))
            || tokens.contains { lowerScan.contains($0.lowercased()) }
    }

    private static func threadSceneRelevanceScore(
        _ thread: ProspectiveThread,
        onStageIDs: Set<String>,
        lowerScan: String
    ) -> Int {
        var score = 0
        if thread.relatedEntityIDs.contains(where: { onStageIDs.contains($0) }) {
            score += 3
        }
        if threadActivationCueMatches(thread, lowerScan: lowerScan) {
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
        lowerScan: String
    ) -> String? {
        guard !state.episodicEvents.isEmpty else { return nil }
        let scored = state.episodicEvents.values
            .map { event -> (event: EpisodicEvent, score: Int) in
                var score = event.status == .ongoing ? 1 : 0
                let participantHits = event.participantEntityIDs.filter { onStageIDs.contains($0) }.count
                score += participantHits * 3
                if !lowerScan.isEmpty {
                    let tokens = [event.title, event.scene, event.arcTitle]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { $0.count >= 2 }
                    if tokens.contains(where: { lowerScan.contains($0.lowercased()) }) {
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
