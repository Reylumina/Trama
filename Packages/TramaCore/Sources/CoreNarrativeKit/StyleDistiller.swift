import CoreContextKit
import CoreModelKit
import Foundation

/// 文风提炼器：按预算分段统计语言特征，抽取原著示范节选并生成仿写模板。
public enum StyleDistiller {

    /// 明确请求对白/对话语气场景的意图词表。
    public static let dialogueIntentKeywords = [
        "对话", "对白", "交谈", "争吵", "质问", "谈话", "辩论", "套话", "审问",
    ]

    public static func requestsDialogue(_ text: String) -> Bool {
        dialogueIntentKeywords.contains { text.contains($0) }
    }

    private struct QuoteTracker {
        private static let quotePairs: [Character: Character] = [
            "“": "”",
            "「": "」",
            "『": "』",
        ]

        private var expectedClosers: [Character] = []

        mutating func resetParagraph() {
            expectedClosers.removeAll(keepingCapacity: true)
        }

        mutating func consume(_ ch: Character) -> Bool {
            if let top = expectedClosers.last, ch == top {
                expectedClosers.removeLast()
                return false
            }
            if let closer = Self.quotePairs[ch] {
                expectedClosers.append(closer)
                return false
            }
            if ch == "\"" {
                expectedClosers.append("\"")
                return false
            }
            return !expectedClosers.isEmpty
        }
    }

    public struct LinguisticFingerprint: Equatable, Sendable {
        public let averageSentenceLength: Double
        public let shortSentenceRatio: Double
        public let dialogueRatio: Double
        public let averageParagraphLength: Double

        public init(
            averageSentenceLength: Double,
            shortSentenceRatio: Double,
            dialogueRatio: Double,
            averageParagraphLength: Double
        ) {
            self.averageSentenceLength = averageSentenceLength
            self.shortSentenceRatio = shortSentenceRatio
            self.dialogueRatio = dialogueRatio
            self.averageParagraphLength = averageParagraphLength
        }

        public var summaryLine: String {
            let avgSent = String(format: "%.1f", averageSentenceLength)
            let shortPct = Int((shortSentenceRatio * 100).rounded())
            let dlgPct = Int((dialogueRatio * 100).rounded())
            let avgPara = Int(averageParagraphLength.rounded())
            return "句均 \(avgSent) 字｜短句(≤10字)占比 \(shortPct)%｜对白占比 \(dlgPct)%｜段均 \(avgPara) 字"
        }
    }

    /// 分析文本的客观语言指纹。
    public static func analyzeFingerprint(_ text: String) -> LinguisticFingerprint {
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
        var quoteTracker = QuoteTracker()

        for para in paragraphs {
            totalChars += para.count
            quoteTracker.resetParagraph()
            for ch in para where quoteTracker.consume(ch) {
                dialogueChars += 1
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
    public static func dialogueRatio(of text: String) -> Double {
        var totalChars = 0
        var dialogueChars = 0
        var quoteTracker = QuoteTracker()
        for ch in text {
            if ch.isNewline {
                quoteTracker.resetParagraph()
                continue
            }
            if ch.isWhitespace { continue }
            totalChars += 1
            if quoteTracker.consume(ch) {
                dialogueChars += 1
            }
        }
        return totalChars > 0 ? Double(dialogueChars) / Double(totalChars) : 0
    }

    /// 统计文本末尾连续对白段落数（段首直接开口或段内对白占比达到 45% 视为对白段）。
    public static func trailingConsecutiveDialogueParagraphs(in text: String) -> Int {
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

    public struct RegisterProfile: Codable, Hashable, Sendable {
        public var sceneType: String?
        public var tempo: String?
        public var dialogueDensity: String?
        public var technique: String

        public init(
            sceneType: String? = nil,
            tempo: String? = nil,
            dialogueDensity: String? = nil,
            technique: String
        ) {
            self.sceneType = sceneType
            self.tempo = tempo
            self.dialogueDensity = dialogueDensity
            self.technique = technique
        }

        private enum CodingKeys: String, CodingKey {
            case sceneType = "scene_type"
            case tempo
            case dialogueDensity = "dialogue_density"
            case technique
        }

        public var displayLabel: String {
            let cleanTechnique = technique.trimmingCharacters(in: .whitespacesAndNewlines)
            var tags: [String] = []
            if let sceneType, !sceneType.isEmpty { tags.append("场景:\(sceneType)") }
            if let tempo, !tempo.isEmpty { tags.append("节奏:\(tempo)") }
            if let dialogueDensity, !dialogueDensity.isEmpty { tags.append("对白:\(dialogueDensity)") }
            guard !tags.isEmpty else { return cleanTechnique }
            let header = "[\(tags.joined(separator: "｜"))]"
            return cleanTechnique.isEmpty ? header : "\(header) \(cleanTechnique)"
        }
    }

    /// 构造文风提炼请求，结合样章与语言统计生成简短仿写规范。
    public static func distillMessages(
        sampleText: String,
        fingerprint: LinguisticFingerprint,
        existingTemplate: String,
        inputBudget: Int
    ) -> [LLMMessage] {
        let system = """
        根据给定样章与语言统计，提炼可直接执行的中文仿写规范（450 字以内）。
        聚焦可迁移的句式、节奏、用词与段落组织，可用简短原词作例证，跳过剧情复述与泛泛评价。

        按以下三个小标题分块（小标题单独成行，下方用纯文本短句分条）：

        节奏与对白基线
        结合统计说明叙述与对白比例、句长节律、段落密度，以及对白与动作、环境的穿插方式。

        核心笔法
        概括视角边界、用词习惯、感官与心理描写分寸、转场与段尾处理（最多 5 条，样章未体现的直接省略）。

        本书应避开的写法
        仅依据原著笔触列出不超过 5 条与之相悖的具体写法，证据不足则省略。

        仅概括全书常态，允许随场景自然浮动。已有仿写模板非空时，在其基础上融合去重并保持精炼。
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

    /// 按输入预算做全书分层信息密度优选采样。
    public static func buildOverviewSample(from text: String, tokenBudget: Int) -> String {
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
            let dialogueAlignment = (1.0 - min(1.0, abs(chunkDialogueRatio - targetDialogueRatio) * 2.0)) * 10.0
            let lengthFactor = min(1.0, Double(count) / 350.0)
            let paceScore = Double(sentEndCount) * 1.4 + Double(commaCount) * 0.35 + Double(paraCount) * 0.8
            return (paceScore + dialogueAlignment) * lengthFactor
        }

        let scores = chunks.map(styleRichnessScore)
        var selectedIndices: [Int] = []
        if maxSegments == 1 {
            let best = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? 0
            selectedIndices = [best]
        } else {
            for bucket in 0..<maxSegments {
                let start = (bucket * chunks.count) / maxSegments
                let end = max(start + 1, ((bucket + 1) * chunks.count) / maxSegments)
                let clampedEnd = min(chunks.count, end)
                if bucket == 0 {
                    let headEnd = min(clampedEnd, start + 2)
                    let best = (start..<headEnd).max(by: { scores[$0] < scores[$1] }) ?? start
                    selectedIndices.append(best)
                } else {
                    let best = (start..<clampedEnd).max(by: { scores[$0] < scores[$1] }) ?? start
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

    public static let exemplarPromptsJSONSchema: JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "required": .array([.string("items")]),
            "properties": .object([
                "items": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "additionalProperties": .bool(false),
                        "required": .array([
                            .string("scene_type"),
                            .string("tempo"),
                            .string("dialogue_density"),
                            .string("technique"),
                        ]),
                        "properties": .object([
                            "scene_type": .object([
                                "type": .string("string"),
                                "enum": .array([.string("动作"), .string("对白"), .string("描写"), .string("心理"), .string("转场")]),
                            ]),
                            "tempo": .object([
                                "type": .string("string"),
                                "enum": .array([.string("快"), .string("中"), .string("慢")]),
                            ]),
                            "dialogue_density": .object([
                                "type": .string("string"),
                                "enum": .array([.string("低"), .string("中"), .string("高")]),
                            ]),
                            "technique": .object(["type": .string("string")]),
                        ]),
                    ]),
                ]),
            ]),
    ])

    private struct ExemplarRegistersEnvelope: Decodable {
        let items: [RegisterProfile]
    }

    /// 为抽取的原著节选生成结构化语域标签与简短写作技法说明。
    public static func exemplarPromptsMessages(
        for passages: [String],
        fingerprint: LinguisticFingerprint? = nil
    ) -> [LLMMessage] {
        let statHint = fingerprint.map { "参考语言统计：\($0.summaryLine)\n" } ?? ""
        let system = """
        \(statHint)按输入顺序为每段原著节选生成结构化语域标签与 25 至 45 字的写作技法说明。仅输出单个合法 JSON 对象：
        {"items":[{"scene_type":"动作|对白|描写|心理|转场","tempo":"快|中|慢","dialogue_density":"低|中|高","technique":"..."}]}
        """
        let numbered = passages.enumerated().map { idx, text in
            "[\(idx + 1)]\n\(text)"
        }.joined(separator: "\n\n")
        return [.system(system), .user(numbered)]
    }

    /// 解析语域标签展示串；匹配标准结构标签时还原字段，否则回退为纯技法文本。
    public static func parseRegister(from rawLabel: String) -> RegisterProfile {
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = trimmed.firstMatch(of: #/^\[场景:([^｜\]]+)｜节奏:([^｜\]]+)｜对白:([^\]]+)\]\s*(.*)$/#) else {
            return RegisterProfile(technique: trimmed)
        }
        let rest = String(match.output.4).trimmingCharacters(in: .whitespacesAndNewlines)
        return RegisterProfile(
            sceneType: String(match.output.1),
            tempo: String(match.output.2),
            dialogueDensity: String(match.output.3),
            technique: rest.isEmpty ? trimmed : rest
        )
    }

    /// 解析结构化语域标签数组；若 JSON 无效或数量不匹配则返回空数组。
    public static func parseExemplarRegisters(_ raw: String, count: Int) -> [RegisterProfile] {
        guard let decoded = JSONExtract.decode(
            ExemplarRegistersEnvelope.self,
            from: raw,
            allowArrays: false
        ), decoded.items.count == count else {
            return []
        }
        return decoded.items.map { item in
            RegisterProfile(
                sceneType: item.sceneType?.trimmingCharacters(in: .whitespacesAndNewlines),
                tempo: item.tempo?.trimmingCharacters(in: .whitespacesAndNewlines),
                dialogueDensity: item.dialogueDensity?.trimmingCharacters(in: .whitespacesAndNewlines),
                technique: String(item.technique.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140))
            )
        }
    }

    // MARK: - 示范节选抽取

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
    public static func selectExemplarPassages(from text: String, maxCount: Int = 5) -> [String] {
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
            { c in
                let overLowDialogue = max(0.0, c.fp.dialogueRatio - 0.15) * 3.0
                return overLowDialogue + c.fp.dialogueRatio * 0.5 + abs(c.fp.shortSentenceRatio - 0.35) * 0.3
            },
            { c in
                let dialogueCap = max(0.35, bookFP.dialogueRatio)
                let overCap = c.fp.dialogueRatio > dialogueCap ? (c.fp.dialogueRatio - dialogueCap) * 3.0 : 0.0
                return (1.0 - c.fp.shortSentenceRatio) + overCap
            },
            { c in
                let floorPenalty = (bookFP.dialogueRatio >= 0.08 && c.fp.dialogueRatio < 0.05) ? 0.6 : 0.0
                let overCeiling = c.fp.dialogueRatio > dialogueCeiling
                    ? (c.fp.dialogueRatio - dialogueCeiling) * 2.5
                    : 0.0
                return abs(c.fp.dialogueRatio - bookFP.dialogueRatio) * 1.2 + floorPenalty + overCeiling
            },
            { c in
                let overDialogue = c.fp.dialogueRatio > 0.22 ? (c.fp.dialogueRatio - 0.22) * 2.5 : 0.0
                let lenNorm = min(1.0, c.fp.averageSentenceLength / max(24.0, safeAvgLen * 1.25))
                return c.fp.shortSentenceRatio * 0.9 + (1.0 - lenNorm) * 0.6 + overDialogue
            },
        ]
    }
}
