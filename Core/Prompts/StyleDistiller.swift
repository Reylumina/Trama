import Foundation

/// 文风提炼器：按预算分段统计语言特征，抽取原著示范节选并生成仿写模板。
enum StyleDistiller {

    struct LinguisticFingerprint {
        let averageSentenceLength: Double
        let shortSentenceRatio: Double
        let dialogueRatio: Double
        let averageParagraphLength: Double

        var summaryLine: String {
            let avgSent = String(format: "%.1f", averageSentenceLength)
            let shortPct = Int((shortSentenceRatio * 100).rounded())
            let dlgPct = Int((dialogueRatio * 100).rounded())
            let avgPara = Int(averageParagraphLength.rounded())
            return "句均 \(avgSent) 字｜短句(≤10字)占比 \(shortPct)%｜对白占比 \(dlgPct)%｜段均 \(avgPara) 字"
        }
    }

    /// 分析文本的客观语言指纹。
    static func analyzeFingerprint(_ text: String) -> LinguisticFingerprint {
        let paragraphs = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else {
            return LinguisticFingerprint(
                averageSentenceLength: 0,
                shortSentenceRatio: 0,
                dialogueRatio: 0,
                averageParagraphLength: 0
            )
        }

        let sentenceSeparators = CharacterSet(charactersIn: "。！？!?；;")
        var sentenceLengths: [Int] = []
        var totalChars = 0
        var dialogueChars = 0
        var inQuote = false

        for para in paragraphs {
            totalChars += para.count
            // 逐段重置引号状态，防止单段未闭合引号污染后续整篇对白占比。
            inQuote = false
            for ch in para {
                if ch == "“" || ch == "「" || ch == "『" {
                    inQuote = true
                } else if ch == "”" || ch == "」" || ch == "』" {
                    inQuote = false
                } else if ch == "\"" {
                    inQuote.toggle()
                } else if inQuote {
                    dialogueChars += 1
                }
            }
            let parts = para.components(separatedBy: sentenceSeparators)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for s in parts {
                sentenceLengths.append(s.count)
            }
        }

        let sentCount = max(1, sentenceLengths.count)
        let avgSent = Double(sentenceLengths.reduce(0, +)) / Double(sentCount)
        let shortCount = sentenceLengths.filter { $0 <= 10 }.count
        let shortRatio = Double(shortCount) / Double(sentCount)
        let dlgRatio = totalChars > 0 ? Double(dialogueChars) / Double(totalChars) : 0
        let avgPara = Double(totalChars) / Double(paragraphs.count)

        return LinguisticFingerprint(
            averageSentenceLength: avgSent,
            shortSentenceRatio: shortRatio,
            dialogueRatio: dlgRatio,
            averageParagraphLength: avgPara
        )
    }

    /// 单遍统计文本对白字符占比，不做分句与数组分配。
    static func dialogueRatio(of text: String) -> Double {
        var totalChars = 0
        var dialogueChars = 0
        var inQuote = false
        for ch in text {
            if ch.isNewline {
                inQuote = false
                continue
            }
            if ch.isWhitespace { continue }
            totalChars += 1
            if ch == "“" || ch == "「" || ch == "『" {
                inQuote = true
            } else if ch == "”" || ch == "」" || ch == "』" {
                inQuote = false
            } else if ch == "\"" {
                inQuote.toggle()
            } else if inQuote {
                dialogueChars += 1
            }
        }
        return totalChars > 0 ? Double(dialogueChars) / Double(totalChars) : 0
    }

    /// 统计文本末尾连续对白段落数（段首直接开口或段内对白占比达到 45% 视为对白段）。
    static func trailingConsecutiveDialogueParagraphs(in text: String) -> Int {
        let paragraphs = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var streak = 0
        for para in paragraphs.reversed() {
            let startsWithQuote = para.first.map { "“「『\"".contains($0) } ?? false
            if startsWithQuote || dialogueRatio(of: para) >= 0.45 {
                streak += 1
            } else {
                break
            }
        }
        return streak
    }

    struct RegisterProfile: Equatable {
        var sceneType: String?
        var tempo: String?
        var dialogueDensity: String?
        var technique: String
    }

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

    /// 构造文风提炼请求，结合样章与语言统计生成简短仿写规范。
    static func distillMessages(
        sampleText: String,
        fingerprint: LinguisticFingerprint,
        existingTemplate: String,
        inputBudget: Int
    ) -> [LLMMessage] {
        let system = """
        根据给定样章与语言统计，提炼可直接执行的中文仿写规范（450 字以内）。
        聚焦可迁移的句式、节奏、用词与段落组织，可用简短原词作例证，不复述剧情，不写泛泛评价。

        按以下三个小标题分块（小标题单独成行，下方用短句分条，不用 >、+、---、代码块或 **）：

        节奏与对白基线
        结合统计说明本书的叙述与对白比例、句长节律、段落密度，以及对白与动作、环境的穿插方式。

        核心笔法
        概括视角边界、用词习惯、感官与心理描写分寸、转场与段尾处理（最多 5 条，样章未体现的直接省略）。

        本书应避开的写法
        仅依据原著笔触列出不超过 5 条与之相悖的具体写法，证据不足则省略。

        只概括全书常态，允许随场景自然浮动。已有仿写模板非空时，在其基础上融合去重并保持精炼。
        """

        let existingNote = existingTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        let reserved = TokenEstimator.estimate(system) + TokenEstimator.estimate(existingNote) + 256
        let sampleTokenBudget = max(512, inputBudget - reserved)
        let sampleSlice = buildOverviewSample(from: sampleText, tokenBudget: sampleTokenBudget)

        let user = """
        参考统计：\(fingerprint.summaryLine)

        已有仿写模板（如有则融合去重，无则忽略）：
        \(existingNote.isEmpty ? "无" : existingNote)

        全书样章：
        \(sampleSlice)
        """
        return [.system(system), .user(user)]
    }

    /// 按输入预算做「全书分层信息密度优选采样」：未超预算时保留全文；
    /// 超预算时把全书切分若干连续区间，在每个区间内挑选兼具对白、句式变化与描写密度的代表段落。
    static func buildOverviewSample(from text: String, tokenBudget: Int) -> String {
        guard TokenEstimator.estimate(text) > tokenBudget else { return text }
        let chunks = WorldDigest.chunks(of: text, tokenBudget: 800, overlapTokens: 0)
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !chunks.isEmpty else {
            return TokenEstimator.trimTail(text, toTokens: tokenBudget)
        }

        let maxSegments = max(1, min(chunks.count, tokenBudget / 820))
        let targetDialogueRatio = analyzeFingerprint(text).dialogueRatio
        func styleRichnessScore(_ chunk: String) -> Double {
            let count = max(1, chunk.count)
            let sentEndCount = chunk.filter { "。！？!?".contains($0) }.count
            let commaCount = chunk.filter { "，；、".contains($0) }.count
            let paraCount = chunk.split(whereSeparator: \.isNewline).filter {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.count
            let chunkDialogueRatio = analyzeFingerprint(chunk).dialogueRatio
            // 优先选对白占比接近全书的片段。
            let dialogueAlignment = (1.0 - min(1.0, abs(chunkDialogueRatio - targetDialogueRatio) * 2.0)) * 10.0
            let lengthFactor = min(1.0, Double(count) / 350.0)
            let paceScore = Double(sentEndCount) * 1.4 + Double(commaCount) * 0.35 + Double(paraCount) * 0.8
            return (paceScore + dialogueAlignment) * lengthFactor
        }

        var selectedIndices: [Int] = []
        if maxSegments == 1 {
            let best = chunks.indices.max(by: { styleRichnessScore(chunks[$0]) < styleRichnessScore(chunks[$1]) }) ?? 0
            selectedIndices = [best]
        } else {
            for bucket in 0..<maxSegments {
                let start = (bucket * chunks.count) / maxSegments
                let end = max(start + 1, ((bucket + 1) * chunks.count) / maxSegments)
                let clampedEnd = min(chunks.count, end)
                if bucket == 0 {
                    // 首区间优先保留开篇定调（前两段内择优），兼顾首章笔触。
                    let headEnd = min(clampedEnd, start + 2)
                    let best = (start..<headEnd).max(by: { styleRichnessScore(chunks[$0]) < styleRichnessScore(chunks[$1]) }) ?? start
                    selectedIndices.append(best)
                } else {
                    let best = (start..<clampedEnd).max(by: { styleRichnessScore(chunks[$0]) < styleRichnessScore(chunks[$1]) }) ?? start
                    if selectedIndices.last != best {
                        selectedIndices.append(best)
                    }
                }
            }
        }

        var parts: [String] = []
        var usedTokens = 0
        for idx in selectedIndices {
            let block = chunks[idx]
            let cost = TokenEstimator.estimate(block)
            if !parts.isEmpty && usedTokens + cost > tokenBudget { break }
            parts.append(block)
            usedTokens += cost
        }
        return parts.joined(separator: "\n\n---\n\n")
    }

    /// 为抽取的原著节选生成结构化语域标签与简短写作技法说明。
    static func exemplarPromptsMessages(
        for passages: [String],
        fingerprint: LinguisticFingerprint? = nil
    ) -> [LLMMessage] {
        let statHint = fingerprint.map { "参考语言统计：\($0.summaryLine)\n" } ?? ""
        let system = """
        \(statHint)为下面每段原著节选各输出一行语域标签与写作技法，格式为：
        [场景:<动作|对白|描写|心理|转场>｜节奏:<快|中|慢>｜对白:<低|中|高>] <25至45字写作技法>
        例如：[场景:对白｜节奏:中｜对白:高] 以日常物件与动作隔开问答停顿，借细节推进试探。
        按输入顺序每段输出一行，概括该段的句式、意象或段落技法，不加编号、引号或 Markdown。
        """
        let numbered = passages.enumerated().map { idx, text in
            "[\(idx + 1)]\n\(text)"
        }.joined(separator: "\n\n")
        return [.system(system), .user(numbered)]
    }

    /// 解析语域标签与技法指令；无方括号标签时回退为纯技法文本。
    static func parseRegister(from rawLabel: String) -> RegisterProfile {
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let closeIdx = trimmed.firstIndex(of: "]") else {
            return RegisterProfile(technique: trimmed)
        }

        let header = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
        let rest = String(trimmed[trimmed.index(after: closeIdx)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var sceneType: String?
        var tempo: String?
        var dialogueDensity: String?

        let normalizedHeader = header
            .replacingOccurrences(of: "|", with: "｜")
            .replacingOccurrences(of: ":", with: "：")
        for part in normalizedHeader.components(separatedBy: "｜") {
            let kv = part.components(separatedBy: "：")
            guard kv.count >= 2 else { continue }
            let key = kv[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let val = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if key.contains("场景") {
                if val.contains("动作") || val.contains("打斗") || val.contains("战斗") {
                    sceneType = "动作"
                } else if val.contains("对白") || val.contains("对话") {
                    sceneType = "对白"
                } else if val.contains("心理") || val.contains("独白") {
                    sceneType = "心理"
                } else if val.contains("转场") || val.contains("过渡") {
                    sceneType = "转场"
                } else if val.contains("描写") || val.contains("叙述") || val.contains("氛围") {
                    sceneType = "描写"
                }
            } else if key.contains("节奏") {
                if val.contains("快") { tempo = "快" }
                else if val.contains("慢") { tempo = "慢" }
                else if val.contains("中") { tempo = "中" }
            } else if key.contains("对白") {
                if val.contains("高") { dialogueDensity = "高" }
                else if val.contains("低") { dialogueDensity = "低" }
                else if val.contains("中") { dialogueDensity = "中" }
            }
        }

        return RegisterProfile(
            sceneType: sceneType,
            tempo: tempo,
            dialogueDensity: dialogueDensity,
            technique: rest.isEmpty ? trimmed : rest
        )
    }

    /// 解析反推指令列表；若行数不匹配或为空则按位置安全回退。
    static func parseExemplarPrompts(_ raw: String, count: Int) -> [String] {
        let lines = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count == count else { return [] }
        return lines.map { line in
            let cleaned = line.replacingOccurrences(
                of: #"^(\[\d+\]|\d+[\.、\)]|[-•])\s*"#,
                with: "",
                options: .regularExpression
            )
            return String(cleaned.prefix(140))
        }
    }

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

        let trimmedInstruction = instructionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedQuery = queryText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let orderedSamples: [PromptAssembly.Corpus]
        if !trimmedQuery.isEmpty || !trimmedInstruction.isEmpty {
            // 仅用本轮指令做关键词匹配，避免正文高频词锁死特定样本；无独立指令时回退兼容 queryText。
            let keywordSource = instructionText != nil ? trimmedInstruction : trimmedQuery
            let queryTokens = keywordSource.isEmpty ? [] : Set(ManuscriptIndex.tokenize(keywordSource))
            let fingerprintSource = trimmedQuery.isEmpty ? trimmedInstruction : trimmedQuery
            let queryFP = analyzeFingerprint(fingerprintSource)

            var scored = samples.enumerated()
                .compactMap { idx, entry -> (offset: Int, element: PromptAssembly.Corpus, score: Double)? in
                    guard let score = exemplarMatchScore(
                        entry,
                        queryTokens: queryTokens,
                        queryFingerprint: queryFP,
                        baselineDialogueRatio: baselineDialogueRatio,
                        keywordSource: keywordSource
                    ) else {
                        // MUSE (2609.15188): 语域严重错配的范例会拉低全维度表现，宁缺毋滥。
                        return nil
                    }
                    return (idx, entry, score)
                }
                .sorted { lhs, rhs in
                    let lBucket = Int((lhs.score * 1000.0).rounded())
                    let rBucket = Int((rhs.score * 1000.0).rounded())
                    if lBucket != rBucket { return lBucket > rBucket }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)

            if anchorCentroid, maxCount >= 2, let centroid = samples.first, !scored.isEmpty {
                // 仅当质心本身通过语域筛选（仍在 scored 中）时置顶，避免在抑对话等场景强行回注被滤除的质心。
                if scored.contains(where: { $0.entryID == centroid.entryID }),
                   !scored.prefix(maxCount).contains(where: { $0.entryID == centroid.entryID }) {
                    let rest = scored.filter { $0.entryID != centroid.entryID }
                    scored = [centroid] + rest.prefix(maxCount - 1)
                }
            }
            orderedSamples = scored
        } else {
            orderedSamples = samples
        }

        var selected: [(entry: PromptAssembly.Corpus, technique: String)] = []
        var usedTokens = 0

        for entry in orderedSamples.prefix(maxCount) {
            let profile = parseRegister(from: entry.entryName)
            let rawTitle = profile.technique
            let isPlaceholder = rawTitle.isEmpty || rawTitle.hasPrefix("原著节选") || rawTitle.hasPrefix("原著范文")
            let technique = isPlaceholder
                ? "保持本书的句式节奏与描写分寸。"
                : rawTitle
            let pairCost = TokenEstimator.estimate(technique) + TokenEstimator.estimate(entry.text) + 40
            if let tokenBudget, !selected.isEmpty, usedTokens + pairCost > tokenBudget {
                break
            }
            if let tokenBudget, selected.isEmpty, pairCost > tokenBudget {
                break
            }
            selected.append((entry, technique))
            usedTokens += pairCost
        }
        return selected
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

        let explicitDialogueRequest = ["对话", "对白", "交谈", "争吵", "质问", "谈话", "辩论", "套话", "审问"]
            .contains { keywordSource.contains($0) }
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
