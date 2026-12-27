import Foundation
import CoreNarrativeKit
import CoreTextKit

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

    private struct ScoredThread {
        let thread: ProspectiveThread
        let score: Int

        func isOrderedBeforeReady(_ other: Self) -> Bool {
            let lhsMatched = score > 0
            let rhsMatched = other.score > 0
            if lhsMatched != rhsMatched { return lhsMatched }
            if score != other.score { return score > other.score }
            let lhsReady = thread.state == .ready
            let rhsReady = other.thread.state == .ready
            if lhsReady != rhsReady { return lhsReady }
            if thread.updatedAt != other.thread.updatedAt {
                return thread.updatedAt > other.thread.updatedAt
            }
            return thread.id < other.thread.id
        }

        func isOrderedBeforePending(_ other: Self) -> Bool {
            if score != other.score { return score > other.score }
            if thread.updatedAt != other.thread.updatedAt {
                return thread.updatedAt > other.thread.updatedAt
            }
            return thread.id < other.thread.id
        }
    }

    private static func selectSceneThreads(
        state: NarrativeSnapshot,
        onStageIDs: Set<String>,
        lowerScan: String
    ) -> (ready: [ProspectiveThread], pending: [ProspectiveThread]) {
        let readyCandidates = state.threads.values.filter {
            $0.state == .ready || ($0.state == .enacted && $0.recurrence == .recurring)
        }
        let scoredReadyThreads: [ScoredThread] = readyCandidates
            .map { thread in
                ScoredThread(
                    thread: thread,
                    score: threadSceneRelevanceScore(thread, onStageIDs: onStageIDs, lowerScan: lowerScan)
                )
            }
            .sorted { $0.isOrderedBeforeReady($1) }

        let sceneMatchedReady = scoredReadyThreads.filter { $0.score > 0 }.map(\.thread)
        let selectedReadyThreads = sceneMatchedReady.isEmpty
            ? Array(scoredReadyThreads.prefix(2).map(\.thread))
            : Array(sceneMatchedReady.prefix(3))

        let pendingCandidates = state.threads.values.filter {
            $0.state == .pending && threadActivationCueMatches($0, lowerScan: lowerScan)
        }
        let scoredPendingThreads: [ScoredThread] = pendingCandidates
            .map { thread in
                ScoredThread(
                    thread: thread,
                    score: threadSceneRelevanceScore(thread, onStageIDs: onStageIDs, lowerScan: lowerScan)
                )
            }
            .sorted { $0.isOrderedBeforePending($1) }
        let selectedPendingThreads = Array(scoredPendingThreads.prefix(2).map(\.thread))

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
        let povFilter = POVBlindSpotFilter(povCharacterID: povCharacterID, state: state)
        let oneHopOffStagePages = collectOneHopRelatedOffStagePages(
            selectedPages: selectedPages,
            onStageIDs: onStageIDs,
            enabledPages: enabledPages,
            readyThreads: readyThreads,
            state: state,
            povFilter: povFilter
        )
        guard !oneHopOffStagePages.isEmpty else { return nil }

        let lines = oneHopOffStagePages.map { rawPage -> String in
            let page = povFilter.redactedPage(for: rawPage)
            var briefParts: [String] = []
            let summaryRaw = [page.summary, page.identity]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            if let summaryRaw {
                let clipped = summaryRaw.count > 60 ? String(summaryRaw.prefix(60)) + "…" : summaryRaw
                briefParts.append("简述：\(clipped)")
            }
            for fact in povFilter.visibleFacts(for: page, in: state).prefix(2) {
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
        return NarrativeText.normalizeName(strippedBranch)
    }

    static func formatQueryConePageLine(
        for rawPage: EntityPage,
        state: NarrativeSnapshot,
        povCharacterID: String?,
        includeInternalID: Bool
    ) -> String {
        let povFilter = POVBlindSpotFilter(povCharacterID: povCharacterID, state: state)
        let page = povFilter.redactedPage(for: rawPage)
        let identityLabel = page.kind.identityLabel
        let summaryLabel = page.kind.summaryLabel
        let boundaryLabel = page.kind.boundariesLabel

        var detailParts: [String] = []
        let cleanIdentity = compactEntitySnippet(page.identity, maxLength: 120)
        if !cleanIdentity.isEmpty {
            detailParts.append("\(identityLabel)：\(cleanIdentity)")
        }
        let cleanSummary = compactEntitySnippet(page.summary, maxLength: 220)
        if !cleanSummary.isEmpty, cleanSummary != cleanIdentity {
            detailParts.append("\(summaryLabel)：\(cleanSummary)")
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
        for fact in povFilter.visibleFacts(for: rawPage, in: state) {
            let attrLabel = localizedFactAttribute(fact.attribute)
            detailParts.append("\(attrLabel)：\(fact.value)")
        }
        if page.kind == .character {
            // POV 隔离：指定视角角色时屏蔽其他角色未公开的秘密认知；盲区优先，单角色最多保留 3 条。
            let visibleBeliefs = povFilter.visibleBeliefs(for: page, in: state)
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
        let sentences = NarrativeText.splitSentences(raw)
        let joined = sentences.joined(separator: " ")
        guard !joined.isEmpty else { return "" }
        guard joined.count > maxLength, maxLength > 24 else { return joined }

        if sentences.count >= 2 {
            let first = sentences[0]
            var keptTail: [String] = []
            var tailCost = 0
            // 优先保留完整首句（核心定位）与末尾最新完整句，不在句中截断。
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
        FactAttribute.localized(raw)
    }

    /// 从已选伏笔的关联实体及在场实体的关系事实出发，做纯符号一跳扩展，补全最多 2 个离场关键实体。
    private static func collectOneHopRelatedOffStagePages(
        selectedPages: [EntityPage],
        onStageIDs: Set<String>,
        enabledPages: [EntityPage],
        readyThreads: [ProspectiveThread],
        state: NarrativeSnapshot,
        povFilter: POVBlindSpotFilter,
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
            povFilter.visibleFacts(for: page, in: state).compactMap { fact -> String? in
                if fact.attribute == FactAttribute.Key.relation || fact.attribute == "关系" {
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
