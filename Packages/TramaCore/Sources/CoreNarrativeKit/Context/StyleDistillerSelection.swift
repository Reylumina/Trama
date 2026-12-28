import CoreContextKit
import Foundation

/// 文风示范样本输入。
public struct StyleCorpusSample: Sendable {
    public var libraryID: String
    public var libraryName: String
    public var entryID: String
    public var entryName: String
    public var category: String
    public var text: String
    public var registerProfile: StyleDistiller.RegisterProfile?

    public init(
        libraryID: String,
        libraryName: String,
        entryID: String,
        entryName: String,
        category: String,
        text: String,
        registerProfile: StyleDistiller.RegisterProfile? = nil
    ) {
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.entryID = entryID
        self.entryName = entryName
        self.category = category
        self.text = text
        self.registerProfile = registerProfile
    }
}

/// 文风示范参考块组装与语域评分匹配。
public extension StyleDistiller {

    // MARK: - 仿写参考块组装

    /// 从语料库挑选最多 `maxSamples` 条仿写样本，放在 `system` 侧隔离参考块中，防止模型误当成前文结尾。
    /// `maxSamples >= 2` 且有匹配样本时，保留全书质心样本（首条）与当前场景最佳匹配样本。
    static func styleReferenceBlock(
        from corpus: [StyleCorpusSample],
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
        以下节选仅示范句式与用词，请直接忽略标签包装及其中的人物与剧情。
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
        from corpus: [StyleCorpusSample],
        maxCount: Int,
        tokenBudget: Int?,
        instructionText: String?,
        queryText: String?,
        baselineDialogueRatio: Double?,
        anchorCentroid: Bool
    ) -> [(entry: StyleCorpusSample, technique: String)] {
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
        let entry: StyleCorpusSample
        let score: Double
    }

    private static func orderedExemplars(
        samples: [StyleCorpusSample],
        maxCount: Int,
        instructionText: String?,
        queryText: String?,
        baselineDialogueRatio: Double?,
        anchorCentroid: Bool
    ) -> [StyleCorpusSample] {
        let trimmedInstruction = instructionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedQuery = queryText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedQuery.isEmpty || !trimmedInstruction.isEmpty else { return samples }

        // 优先用本轮指令分词匹配，无独立指令时回退 queryText。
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
        _ centroid: StyleCorpusSample,
        in scored: [StyleCorpusSample],
        maxCount: Int
    ) -> [StyleCorpusSample] {
        guard scored.contains(where: { $0.entryID == centroid.entryID }),
              !scored.prefix(maxCount).contains(where: { $0.entryID == centroid.entryID })
        else { return scored }
        let rest = scored.filter { $0.entryID != centroid.entryID }
        return [centroid] + rest.prefix(maxCount - 1)
    }

    private static func rankedExemplars(
        samples: [StyleCorpusSample],
        queryTokens: Set<String>,
        queryFP: LinguisticFingerprint,
        baselineDialogueRatio: Double?,
        keywordSource: String
    ) -> [StyleCorpusSample] {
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
        from orderedSamples: [StyleCorpusSample],
        maxCount: Int,
        tokenBudget: Int?
    ) -> [(entry: StyleCorpusSample, technique: String)] {
        var selected: [(entry: StyleCorpusSample, technique: String)] = []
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

    private static func exemplarTechnique(for entry: StyleCorpusSample) -> String {
        let rawTitle = (entry.registerProfile ?? parseRegister(from: entry.entryName)).technique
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
        _ entry: StyleCorpusSample,
        queryTokens: Set<String>,
        queryFingerprint: LinguisticFingerprint,
        baselineDialogueRatio: Double?,
        keywordSource: String
    ) -> Double? {
        let profile = entry.registerProfile ?? parseRegister(from: entry.entryName)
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
