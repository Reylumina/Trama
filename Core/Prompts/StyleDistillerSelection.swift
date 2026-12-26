import CoreContextKit
import CoreNarrativeKit
import Foundation

/// 文风示范节选抽取、语域评分匹配与参考块组装。
extension StyleDistiller {

    private struct ExemplarCandidate {
        let index: Int
        let text: String
        let fp: LinguisticFingerprint
    }

    private static let exemplarMinChars = 180
    private static let exemplarMinSentences = 3
    private static let exemplarChunkTokenBudget = 400
    private static let exemplarScoreBucketScale = 200.0

    /// 按语言特征与篇章分布抽取最多 `maxCount` 段原著示范节选。
    /// 第 0 位取最接近全书平均特征的基准段，其余覆盖不同节奏与对白密度。
    static func selectExemplarPassages(from text: String, maxCount: Int = 5) -> [String] {
        guard maxCount > 0 else { return [] }
        let candidates = buildExemplarCandidates(from: text)
        guard !candidates.isEmpty else { return [] }

        let bookFP = analyzeFingerprint(text)
        let dialogueCeiling = max(0.55, bookFP.dialogueRatio + 0.25)
        let safeAvgLen = max(12.0, bookFP.averageSentenceLength)
        let centroidScorer: (ExemplarCandidate) -> Double = { candidate in
            centroidDistance(
                candidate,
                bookFP: bookFP,
                dialogueCeiling: dialogueCeiling,
                safeAvgLen: safeAvgLen,
                totalCandidates: candidates.count
            )
        }

        guard let centroid = bestCandidate(in: candidates, score: centroidScorer) else {
            return []
        }
        if maxCount == 1 { return [centroid.text] }
        if candidates.count <= maxCount {
            let others = candidates.filter { $0.index != centroid.index }.map(\.text)
            return Array(([centroid.text] + others).prefix(maxCount))
        }

        var selectedIndices = [centroid.index]
        var usedIndices: Set<Int> = [centroid.index]
        let minGap = max(1, candidates.count / (maxCount * 2))

        for scorer in registerSlotScorers(bookFP: bookFP, dialogueCeiling: dialogueCeiling, safeAvgLen: safeAvgLen) {
            guard selectedIndices.count < maxCount else { break }
            pickNextCandidate(
                from: candidates,
                selected: &selectedIndices,
                used: &usedIndices,
                minGap: minGap,
                score: scorer
            )
        }
        while selectedIndices.count < maxCount && usedIndices.count < candidates.count {
            pickNextCandidate(
                from: candidates,
                selected: &selectedIndices,
                used: &usedIndices,
                minGap: minGap,
                score: centroidScorer
            )
        }
        return selectedIndices.map { candidates[$0].text }
    }

    private static func buildExemplarCandidates(from text: String) -> [ExemplarCandidate] {
        let sentenceEnds = CharacterSet(charactersIn: "。！？!?")
        let chunks = WorldDigest.chunks(of: text, tokenBudget: exemplarChunkTokenBudget, overlapTokens: 0)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { chunk in
                guard chunk.count >= exemplarMinChars else { return false }
                return chunk.unicodeScalars.filter { sentenceEnds.contains($0) }.count >= exemplarMinSentences
            }
        return chunks.enumerated().map { idx, chunk in
            ExemplarCandidate(index: idx, text: chunk, fp: analyzeFingerprint(chunk))
        }
    }

    private static func centroidDistance(
        _ c: ExemplarCandidate,
        bookFP: LinguisticFingerprint,
        dialogueCeiling: Double,
        safeAvgLen: Double,
        totalCandidates: Int
    ) -> Double {
        let dialogueDist = abs(c.fp.dialogueRatio - bookFP.dialogueRatio)
        let shortDist = abs(c.fp.shortSentenceRatio - bookFP.shortSentenceRatio)
        let lenDist = min(1.5, abs(c.fp.averageSentenceLength - bookFP.averageSentenceLength) / safeAvgLen)
        let dialogueSpike = c.fp.dialogueRatio > dialogueCeiling
            ? (c.fp.dialogueRatio - dialogueCeiling) * 2.5
            : 0.0
        let openingPenalty = (totalCandidates >= 6 && c.index == 0) ? 0.12 : 0.0
        return dialogueDist + shortDist * 0.7 + lenDist * 0.5 + dialogueSpike + openingPenalty
    }

    private static func bestCandidate(
        in pool: [ExemplarCandidate],
        score: (ExemplarCandidate) -> Double
    ) -> ExemplarCandidate? {
        pool.min { lhs, rhs in
            let lBucket = Int((score(lhs) * exemplarScoreBucketScale).rounded())
            let rBucket = Int((score(rhs) * exemplarScoreBucketScale).rounded())
            if lBucket != rBucket { return lBucket < rBucket }
            return lhs.index < rhs.index
        }
    }

    private static func pickNextCandidate(
        from candidates: [ExemplarCandidate],
        selected: inout [Int],
        used: inout Set<Int>,
        minGap: Int,
        score: (ExemplarCandidate) -> Double
    ) {
        let remaining = candidates.filter { !used.contains($0.index) }
        guard !remaining.isEmpty else { return }
        let spaced = remaining.filter { candidate in
            selected.allSatisfy { abs(candidate.index - $0) >= minGap }
        }
        guard let best = bestCandidate(in: spaced.isEmpty ? remaining : spaced, score: score) else { return }
        used.insert(best.index)
        selected.append(best.index)
    }

    private static func registerSlotScorers(
        bookFP: LinguisticFingerprint,
        dialogueCeiling: Double,
        safeAvgLen: Double
    ) -> [(ExemplarCandidate) -> Double] {
        [
            // 槽位 1：低对白叙述/描写段
            { c in
                let overLowDialogue = max(0.0, c.fp.dialogueRatio - 0.15) * 3.0
                return overLowDialogue + c.fp.dialogueRatio * 0.5 + abs(c.fp.shortSentenceRatio - 0.35) * 0.3
            },
            // 槽位 2：快节奏短句段（抑高对白）
            { c in
                let dialogueCap = max(0.35, bookFP.dialogueRatio)
                let overCap = c.fp.dialogueRatio > dialogueCap ? (c.fp.dialogueRatio - dialogueCap) * 3.0 : 0.0
                return (1.0 - c.fp.shortSentenceRatio) + overCap
            },
            // 槽位 3：叙事与对白平衡段
            { c in
                let floorPenalty = (bookFP.dialogueRatio >= 0.08 && c.fp.dialogueRatio < 0.05) ? 0.6 : 0.0
                let overCeiling = c.fp.dialogueRatio > dialogueCeiling
                    ? (c.fp.dialogueRatio - dialogueCeiling) * 2.5
                    : 0.0
                return abs(c.fp.dialogueRatio - bookFP.dialogueRatio) * 1.2 + floorPenalty + overCeiling
            },
            // 槽位 4：舒缓长句/心理段
            { c in
                let overDialogue = c.fp.dialogueRatio > 0.22 ? (c.fp.dialogueRatio - 0.22) * 2.5 : 0.0
                let lenNorm = min(1.0, c.fp.averageSentenceLength / max(24.0, safeAvgLen * 1.25))
                return c.fp.shortSentenceRatio * 0.9 + (1.0 - lenNorm) * 0.6 + overDialogue
            },
        ]
    }

    // MARK: - 仿写参考块组装

    /// 从语料库中挑选最多 `maxSamples` 条「仿写样本」，封装为显式隔离的只读参考块（`system` 侧），
    /// 避免伪装成 `role: "assistant"` 对话轮次导致模型将其误认为前文结尾。
    /// 当 `maxSamples` 不少于 2 且存在匹配样本时，固定保留全书主基调质心样本（首条）与当前场景最佳匹配样本。
    static func styleReferenceBlock(
        from corpus: [PromptAssembly.Corpus],
        maxSamples: Int = 2,
        tokenBudget: Int? = nil,
        instructionText: String? = nil,
        queryText: String? = nil,
        baselineDialogueRatio: Double? = nil
    ) -> (block: PromptBlock?, injectedEntryIDs: Set<String>) {
        let picked = selectExemplars(
            from: corpus,
            maxCount: maxSamples,
            tokenBudget: tokenBudget,
            instructionText: instructionText,
            queryText: queryText,
            baselineDialogueRatio: baselineDialogueRatio,
            anchorCentroid: true
        )
        guard !picked.isEmpty else { return (nil, []) }

        let sections = picked.enumerated().map { idx, item in
            let safeTechnique = item.technique
                .replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return """
            <style_reference index="\(idx + 1)" technique="\(safeTechnique)" do_not_continue="true">
            \(item.entry.text)
            </style_reference>
            """
        }
        let body = """
        <style_reference_only do_not_continue="true">
        以下节选仅作句式与用词示范，忽略标签包装，不续写其中人物或剧情。
        \(sections.joined(separator: "\n\n"))
        </style_reference_only>
        """
        let block = PromptBlock(
            key: "corpus:style-reference",
            category: .worldbook,
            title: "文风范例（仅仿笔法）",
            body: body
        )
        return (block, Set(picked.map(\.entry.entryID)))
    }

    private static func selectExemplars(
        from corpus: [PromptAssembly.Corpus],
        maxCount: Int,
        tokenBudget: Int?,
        instructionText: String?,
        queryText: String?,
        baselineDialogueRatio: Double?,
        anchorCentroid: Bool
    ) -> [(entry: PromptAssembly.Corpus, technique: String)] {
        guard maxCount > 0 else { return [] }
        let samples = corpus.filter {
            $0.category == "仿写样本"
                && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !samples.isEmpty else { return [] }

        let orderedSamples = orderedExemplars(
            samples: samples,
            maxCount: maxCount,
            instructionText: instructionText,
            queryText: queryText,
            baselineDialogueRatio: baselineDialogueRatio,
            anchorCentroid: anchorCentroid
        )
        return budgetedExemplars(
            from: orderedSamples,
            maxCount: maxCount,
            tokenBudget: tokenBudget
        )
    }

    private struct ScoredExemplar {
        let offset: Int
        let entry: PromptAssembly.Corpus
        let score: Double
    }

    private static func orderedExemplars(
        samples: [PromptAssembly.Corpus],
        maxCount: Int,
        instructionText: String?,
        queryText: String?,
        baselineDialogueRatio: Double?,
        anchorCentroid: Bool
    ) -> [PromptAssembly.Corpus] {
        let trimmedInstruction = instructionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedQuery = queryText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedQuery.isEmpty || !trimmedInstruction.isEmpty else { return samples }

        // 仅用本轮指令做关键词匹配，避免正文高频词锁死特定样本；无独立指令时回退兼容 queryText。
        let keywordSource = instructionText != nil ? trimmedInstruction : trimmedQuery
        let queryTokens = keywordSource.isEmpty ? [] : Set(ManuscriptIndex.tokenize(keywordSource))
        let fingerprintSource = trimmedQuery.isEmpty ? trimmedInstruction : trimmedQuery
        let queryFP = analyzeFingerprint(fingerprintSource)
        var scored = rankedExemplars(
            samples: samples,
            queryTokens: queryTokens,
            queryFP: queryFP,
            baselineDialogueRatio: baselineDialogueRatio,
            keywordSource: keywordSource
        )
        if anchorCentroid, maxCount >= 2, let centroid = samples.first, !scored.isEmpty {
            scored = pinningCentroid(centroid, in: scored, maxCount: maxCount)
        }
        return scored
    }

    /// 质心仅在通过语域筛选时置顶，避免在抑对话等场景强行回注被滤除的质心。
    private static func pinningCentroid(
        _ centroid: PromptAssembly.Corpus,
        in scored: [PromptAssembly.Corpus],
        maxCount: Int
    ) -> [PromptAssembly.Corpus] {
        guard scored.contains(where: { $0.entryID == centroid.entryID }),
              !scored.prefix(maxCount).contains(where: { $0.entryID == centroid.entryID })
        else { return scored }
        let rest = scored.filter { $0.entryID != centroid.entryID }
        return [centroid] + rest.prefix(maxCount - 1)
    }

    private static func rankedExemplars(
        samples: [PromptAssembly.Corpus],
        queryTokens: Set<String>,
        queryFP: LinguisticFingerprint,
        baselineDialogueRatio: Double?,
        keywordSource: String
    ) -> [PromptAssembly.Corpus] {
        samples.enumerated()
            .compactMap { idx, entry -> ScoredExemplar? in
                guard let score = exemplarMatchScore(
                    entry,
                    queryTokens: queryTokens,
                    queryFingerprint: queryFP,
                    baselineDialogueRatio: baselineDialogueRatio,
                    keywordSource: keywordSource
                ) else {
                    // 语域严重错配的范例会拉低全维度表现，宁缺毋滥。
                    return nil
                }
                return ScoredExemplar(offset: idx, entry: entry, score: score)
            }
            .sorted { lhs, rhs in
                let lBucket = Int((lhs.score * 1000.0).rounded())
                let rBucket = Int((rhs.score * 1000.0).rounded())
                if lBucket != rBucket { return lBucket > rBucket }
                return lhs.offset < rhs.offset
            }
            .map(\.entry)
    }

    private static func budgetedExemplars(
        from orderedSamples: [PromptAssembly.Corpus],
        maxCount: Int,
        tokenBudget: Int?
    ) -> [(entry: PromptAssembly.Corpus, technique: String)] {
        var selected: [(entry: PromptAssembly.Corpus, technique: String)] = []
        var usedTokens = 0
        for entry in orderedSamples.prefix(maxCount) {
            let technique = exemplarTechnique(for: entry)
            let pairCost = TokenEstimator.estimate(technique) + TokenEstimator.estimate(entry.text) + 40
            guard canAppendExemplar(
                cost: pairCost,
                usedTokens: usedTokens,
                hasSelection: !selected.isEmpty,
                tokenBudget: tokenBudget
            ) else { break }
            selected.append((entry, technique))
            usedTokens += pairCost
        }
        return selected
    }

    private static func exemplarTechnique(for entry: PromptAssembly.Corpus) -> String {
        let rawTitle = parseRegister(from: entry.entryName).technique
        let isPlaceholder = rawTitle.isEmpty
            || rawTitle.hasPrefix("原著节选")
            || rawTitle.hasPrefix("原著范文")
        return isPlaceholder ? "保持本书的句式节奏与描写分寸。" : rawTitle
    }

    private static func canAppendExemplar(
        cost: Int,
        usedTokens: Int,
        hasSelection: Bool,
        tokenBudget: Int?
    ) -> Bool {
        guard let tokenBudget else { return true }
        if hasSelection {
            return usedTokens + cost <= tokenBudget
        }
        return cost <= tokenBudget
    }

    private static func inferredRequestedSceneType(from keywordSource: String) -> String? {
        if ["动作", "打斗", "交锋", "搏杀", "追逐", "战斗", "格斗", "刺杀"].contains(where: { keywordSource.contains($0) }) {
            return "动作"
        }
        if ["对话", "对白", "交谈", "争吵", "质问", "谈话", "试探"].contains(where: { keywordSource.contains($0) }) {
            return "对白"
        }
        if ["描写", "景物", "环境", "氛围", "白描", "肖像", "穿行", "赶路", "荒原"].contains(where: { keywordSource.contains($0) }) {
            return "描写"
        }
        if ["心理", "独白", "回忆", "思索"].contains(where: { keywordSource.contains($0) }) {
            return "心理"
        }
        if ["转场", "过渡", "衔接"].contains(where: { keywordSource.contains($0) }) {
            return "转场"
        }
        return nil
    }

    private static func exemplarMatchScore(
        _ entry: PromptAssembly.Corpus,
        queryTokens: Set<String>,
        queryFingerprint: LinguisticFingerprint,
        baselineDialogueRatio: Double?,
        keywordSource: String
    ) -> Double? {
        let profile = parseRegister(from: entry.entryName)
        let entryTokens = Set(ManuscriptIndex.tokenize(profile.technique + " " + entry.entryName))
        let overlapCount = queryTokens.intersection(entryTokens).count
        let textFP = analyzeFingerprint(entry.text)

        let suppressDialogue = [
            "减少对话", "少对话", "少写对话", "减少对白", "少对白", "不要对话",
            "以叙述为主", "多写描写", "多描写", "多写动作", "少说话", "降低对话", "压低对话",
        ].contains { keywordSource.contains($0) }
        if suppressDialogue && (textFP.dialogueRatio > 0.25 || profile.dialogueDensity == "高" || profile.sceneType == "对白") {
            return nil
        }

        let explicitDialogueRequest = StyleDistiller.requestsDialogue(keywordSource)
        // 锚定全书基线（无基线时硬封顶 0.38），避免尾段对白飙升后反过来抬高范例上限形成正反馈。
        let dialogueCap = baselineDialogueRatio.map { min(0.45, max(0.25, $0 + 0.12)) } ?? 0.38
        if !explicitDialogueRequest && (textFP.dialogueRatio > dialogueCap || profile.dialogueDensity == "高") && overlapCount == 0 {
            return nil
        }

        // 语域/场景类型明确冲突且无关键词直连时直接返回 nil（宁缺毋滥）。
        let requestedScene = inferredRequestedSceneType(from: keywordSource)
        if let requestedScene, let sampleScene = profile.sceneType, requestedScene != sampleScene {
            return nil
        }

        let targetDialogue = explicitDialogueRequest
            ? queryFingerprint.dialogueRatio
            : (baselineDialogueRatio ?? min(queryFingerprint.dialogueRatio, 0.32))
        let dialogueSim = 1.0 - min(1.0, abs(targetDialogue - textFP.dialogueRatio) * 2.0)
        if overlapCount == 0 && dialogueSim < 0.35 && (requestedScene == nil || requestedScene != profile.sceneType) {
            return nil
        }
        let shortRatioSim = 1.0 - min(
            1.0,
            abs(queryFingerprint.shortSentenceRatio - textFP.shortSentenceRatio) * 2.0
        )

        let registerBonus = computeRegisterBonus(
            requestedScene: requestedScene,
            sampleScene: profile.sceneType,
            label: entry.entryName,
            explicitDialogueRequest: explicitDialogueRequest,
            queryShortSentenceRatio: queryFingerprint.shortSentenceRatio
        )
        let dialogueExcessPenalty: Double
        if !explicitDialogueRequest && textFP.dialogueRatio > dialogueCap {
            dialogueExcessPenalty = -(textFP.dialogueRatio - dialogueCap) * 2.0
        } else if textFP.dialogueRatio > targetDialogue + 0.20 {
            dialogueExcessPenalty = -0.5
        } else {
            dialogueExcessPenalty = 0.0
        }
        return Double(overlapCount) * 1.5
            + dialogueSim * 0.6
            + shortRatioSim * 0.3
            + registerBonus
            + dialogueExcessPenalty
    }

    private static func computeRegisterBonus(
        requestedScene: String?,
        sampleScene: String?,
        label: String,
        explicitDialogueRequest: Bool,
        queryShortSentenceRatio: Double
    ) -> Double {
        if let requestedScene, let sampleScene, requestedScene == sampleScene {
            return 0.8
        }
        var bonus = 0.0
        let isDialogueLabel = label.contains("对白") || label.contains("对话")
        if explicitDialogueRequest && isDialogueLabel {
            bonus += 0.4
        }
        let isFastPaceLabel = label.contains("短句") || label.contains("节奏") || label.contains("动作")
        if queryShortSentenceRatio >= 0.45 && isFastPaceLabel {
            bonus += 0.4
        }
        return bonus
    }
}
