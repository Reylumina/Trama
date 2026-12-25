import Foundation

extension ManuscriptRecallIndex {
    /// 全书完整段落召回：按场景聚类命中，在同场景内桥接区间并按聚类相关性与预算扩展。
    func recallCompletePassages(
        query: String,
        tailText: String = "",
        excludeTrailingUTF16: Int? = nil,
        causalLimit: Int? = nil,
        tokenBudget: Int,
        highConfidenceOnly: Bool = false
    ) -> [RecalledPassage] {
        let effective = effectiveIndex(limitedTo: causalLimit)
        return effective.recallCompletePassagesInternal(
            query: query,
            tailText: tailText,
            excludeTrailingUTF16: excludeTrailingUTF16,
            tokenBudget: tokenBudget,
            highConfidenceOnly: highConfidenceOnly
        )
    }

    private func effectiveIndex(limitedTo causalLimit: Int?) -> ManuscriptRecallIndex {
        guard let causalLimit else { return self }
        let clamped = max(0, min(causalLimit, effectiveUTF16Length))
        guard clamped < effectiveUTF16Length else { return self }
        return ManuscriptRecallIndex(manuscript: sourceText, continuationAnchor: clamped)
    }

    private func tokenCost(from startParagraph: Int, to endParagraph: Int) -> Int {
        guard startParagraph <= endParagraph else { return 0 }
        return paragraphs(in: startParagraph...endParagraph)
            .reduce(0) { $0 + $1.estimatedTokens }
    }

    private static func clusterRelevance(for hits: [RecallScore]) -> Double {
        guard let strongest = hits.map(\.score).max() else { return 0 }
        return strongest * (1.0 + log(Double(max(1, hits.count))))
    }

    private func splitIntervals(
        scene: SceneChunk,
        hits: [RecallScore],
        tokenBudget: Int
    ) -> [RecallInterval] {
        var pending: [[RecallScore]] = [hits]
        var result: [RecallInterval] = []

        while let group = pending.popLast() {
            guard let first = group.first, let last = group.last else { continue }
            let start = first.paragraph.paragraphNumber
            let end = last.paragraph.paragraphNumber
            let cost = tokenCost(from: start, to: end)
            if cost <= tokenBudget {
                result.append(RecallInterval(
                    scene: scene,
                    startParagraph: start,
                    endParagraph: end,
                    hits: group,
                    relevance: Self.clusterRelevance(for: group),
                    estimatedTokens: cost
                ))
                continue
            }

            guard group.count > 1 else { continue }
            var splitIndex = 1
            var widestGap = -1
            for index in 1..<group.count {
                let gap = group[index].paragraph.paragraphNumber
                    - group[index - 1].paragraph.paragraphNumber
                if gap > widestGap {
                    widestGap = gap
                    splitIndex = index
                }
            }
            pending.append(Array(group[..<splitIndex]))
            pending.append(Array(group[splitIndex...]))
        }
        return result
    }

    private func overlapsSelected(
        startParagraph: Int,
        endParagraph: Int,
        selected: [RecallInterval]
    ) -> Bool {
        selected.contains {
            $0.startParagraph <= endParagraph && startParagraph <= $0.endParagraph
        }
    }

    private func recallCompletePassagesInternal(
        query: String,
        tailText: String,
        excludeTrailingUTF16: Int?,
        tokenBudget: Int,
        highConfidenceOnly: Bool
    ) -> [RecalledPassage] {
        guard tokenBudget > 0, !paragraphs.isEmpty else { return [] }
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTail = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveQuery: String
        if cleanQuery.isEmpty {
            effectiveQuery = cleanTail
        } else if ManuscriptTokenizer.weightedQueryTerms(for: cleanQuery).isEmpty {
            effectiveQuery = cleanQuery + "\n" + PromptComposer.codePointTail(cleanTail, limit: 600)
        } else {
            effectiveQuery = cleanQuery
        }
        let exclusionOffset = trailingExclusionOffset(
            tailText: tailText,
            explicit: excludeTrailingUTF16
        )
        func isEligible(_ paragraph: ParagraphChunk) -> Bool {
            guard let exclusionOffset else { return true }
            return NSMaxRange(paragraph.utf16Range) <= exclusionOffset
        }
        let accessible = paragraphs.filter(isEligible)
        guard let accessibleEnd = accessible.last?.paragraphNumber else { return [] }

        let scored = recallScored(query: effectiveQuery, minimumScore: 0.01)
            .filter {
                isEligible($0.paragraph)
                    && sceneByParagraphNumber[$0.paragraph.paragraphNumber] != nil
            }
        guard let top = scored.first else { return [] }
        if highConfidenceOnly,
           !scored.contains(where: {
               $0.hasStrongSignal || $0.bm25Score >= Self.highConfidenceScoreFloor
           }) {
            return []
        }
        let topScore = top.score
        let scoreFloor = max(0.01, topScore * Self.relativeCandidateScoreFloor)
        let candidates = scored.filter { $0.score >= scoreFloor }
        guard !candidates.isEmpty else { return [] }

        var hitsByScene: [String: (scene: SceneChunk, hits: [RecallScore])] = [:]
        for candidate in candidates {
            guard let scene = sceneByParagraphNumber[candidate.paragraph.paragraphNumber] else {
                continue
            }
            if var group = hitsByScene[scene.id] {
                group.hits.append(candidate)
                hitsByScene[scene.id] = group
            } else {
                hitsByScene[scene.id] = (scene: scene, hits: [candidate])
            }
        }

        var intervals: [RecallInterval] = []
        for group in hitsByScene.values {
            let sortedHits = group.hits.sorted {
                $0.paragraph.paragraphNumber < $1.paragraph.paragraphNumber
            }
            intervals.append(contentsOf: splitIntervals(
                scene: group.scene,
                hits: sortedHits,
                tokenBudget: tokenBudget
            ))
        }
        guard !intervals.isEmpty else { return [] }

        let rankedIntervals = intervals.sorted { lhs, rhs in
            if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
            if lhs.scene.chapterNumber != rhs.scene.chapterNumber {
                return lhs.scene.chapterNumber < rhs.scene.chapterNumber
            }
            if lhs.startParagraph != rhs.startParagraph {
                return lhs.startParagraph < rhs.startParagraph
            }
            return lhs.endParagraph < rhs.endParagraph
        }

        var selected: [RecallInterval] = []
        var usedTokens = 0
        for interval in rankedIntervals {
            let sceneStart = interval.scene.startParagraph
            let sceneEnd = min(interval.scene.endParagraph, accessibleEnd)
            guard sceneStart <= sceneEnd else { continue }

            let marginStart = max(sceneStart, interval.startParagraph - Self.contextMarginParagraphs)
            let marginEnd = min(sceneEnd, interval.endParagraph + Self.contextMarginParagraphs)
            let marginTokens = tokenCost(from: marginStart, to: marginEnd)
            let marginFits = marginTokens <= tokenBudget
                && usedTokens + marginTokens <= tokenBudget
                && !overlapsSelected(
                    startParagraph: marginStart,
                    endParagraph: marginEnd,
                    selected: selected
                )
            if marginFits {
                selected.append(RecallInterval(
                    scene: interval.scene,
                    startParagraph: marginStart,
                    endParagraph: marginEnd,
                    hits: interval.hits,
                    relevance: interval.relevance,
                    estimatedTokens: marginTokens
                ))
                usedTokens += marginTokens
                continue
            }

            let baseFits = usedTokens + interval.estimatedTokens <= tokenBudget
                && !overlapsSelected(
                    startParagraph: interval.startParagraph,
                    endParagraph: interval.endParagraph,
                    selected: selected
                )
            if baseFits {
                selected.append(interval)
                usedTokens += interval.estimatedTokens
            }
        }
        guard !selected.isEmpty else { return [] }

        let expansionOrder = selected.indices.sorted { lhs, rhs in
            let left = selected[lhs]
            let right = selected[rhs]
            if left.relevance != right.relevance { return left.relevance > right.relevance }
            if left.scene.chapterNumber != right.scene.chapterNumber {
                return left.scene.chapterNumber < right.scene.chapterNumber
            }
            return left.startParagraph < right.startParagraph
        }
        for index in expansionOrder {
            let interval = selected[index]
            guard interval.hits.count > 1 else { continue }
            let fullStart = interval.scene.startParagraph
            let fullEnd = min(interval.scene.endParagraph, accessibleEnd)
            guard fullStart <= fullEnd,
                  (fullStart < interval.startParagraph || fullEnd > interval.endParagraph) else {
                continue
            }
            let fullTokens = tokenCost(from: fullStart, to: fullEnd)
            let delta = max(0, fullTokens - interval.estimatedTokens)
            guard usedTokens + delta <= tokenBudget else { continue }
            let conflicts = selected.indices.contains { otherIndex in
                guard otherIndex != index else { return false }
                let other = selected[otherIndex]
                return other.startParagraph <= fullEnd && fullStart <= other.endParagraph
            }
            guard !conflicts else { continue }
            selected[index] = RecallInterval(
                scene: interval.scene,
                startParagraph: fullStart,
                endParagraph: fullEnd,
                hits: interval.hits,
                relevance: interval.relevance,
                estimatedTokens: fullTokens
            )
            usedTokens += delta
        }

        let ordered = selected.sorted { lhs, rhs in
            if lhs.scene.chapterNumber != rhs.scene.chapterNumber {
                return lhs.scene.chapterNumber < rhs.scene.chapterNumber
            }
            if lhs.startParagraph != rhs.startParagraph {
                return lhs.startParagraph < rhs.startParagraph
            }
            return lhs.endParagraph < rhs.endParagraph
        }
        return ordered.compactMap { interval -> RecalledPassage? in
            let chunks = paragraphs(in: interval.startParagraph...interval.endParagraph)
            guard !chunks.isEmpty else { return nil }
            let text = chunks.map(\.text).joined(separator: "\n\n")
            let chapterTitle = chapterByNumber[interval.scene.chapterNumber]?.displayTitle ?? "正文"
            return RecalledPassage(
                id: "\(interval.scene.chapterNumber)-\(interval.startParagraph)-\(interval.endParagraph)",
                chapterNumber: interval.scene.chapterNumber,
                chapterTitle: chapterTitle,
                startParagraph: interval.startParagraph,
                endParagraph: interval.endParagraph,
                text: text,
                score: interval.relevance,
                estimatedTokens: interval.estimatedTokens
            )
        }
    }

    private func trailingExclusionOffset(
        tailText: String,
        explicit: Int?
    ) -> Int? {
        if let explicit {
            let clamped = max(0, min(explicit, effectiveUTF16Length))
            guard clamped > 0 else { return nil }
            return effectiveUTF16Length - clamped
        }
        guard !tailText.isEmpty else { return nil }
        let ns = sourceText as NSString
        let tailLength = (tailText as NSString).length
        if tailLength > 0, tailLength <= ns.length {
            let candidateStart = ns.length - tailLength
            let candidate = ns.substring(with: NSRange(location: candidateStart, length: tailLength))
            if candidate == tailText {
                return candidateStart
            }
        }
        let trimmed = tailText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let range = sourceText.range(of: trimmed, options: .backwards) else { return nil }
        let trailing = sourceText[range.upperBound...]
        guard trailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return NSRange(range, in: sourceText).location
    }

    /// 返回完整落入尾段文本的末尾段落号；仅显示后半段的段落保持未读，避免跳过未展示前缀。
    func paragraphNumbersCovered(by tailText: String) -> Set<Int> {
        guard !tailText.isEmpty, !paragraphs.isEmpty else { return [] }
        if let offset = trailingExclusionOffset(tailText: tailText, explicit: nil) {
            let covered = paragraphs
                .filter { $0.utf16Range.location >= offset }
                .map(\.paragraphNumber)
            if !covered.isEmpty { return Set(covered) }
        }
        var covered = Set<Int>()
        for paragraph in paragraphs.reversed() {
            guard tailText.contains(paragraph.text) else { break }
            covered.insert(paragraph.paragraphNumber)
        }
        return covered
    }
}
