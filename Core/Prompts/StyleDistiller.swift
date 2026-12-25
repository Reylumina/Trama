import CoreContextKit
import CoreModelKit
import Foundation

/// 文风提炼器：按预算分段统计语言特征，抽取原著示范节选并生成仿写模板。
enum StyleDistiller {

    /// 明确请求对白/对话语气场景的意图词表。
    static let dialogueIntentKeywords = [
        "对话", "对白", "交谈", "争吵", "质问", "谈话", "辩论", "套话", "审问",
    ]

    static func requestsDialogue(_ text: String) -> Bool {
        dialogueIntentKeywords.contains { text.contains($0) }
    }

    private struct QuoteTracker {
        var inQuote = false

        mutating func resetParagraph() {
            inQuote = false
        }

        /// 推进引号状态；返回当前字符是否为引号内的对白内容字符。
        mutating func consume(_ ch: Character) -> Bool {
            if ch == "“" || ch == "「" || ch == "『" {
                inQuote = true
                return false
            }
            if ch == "”" || ch == "」" || ch == "』" {
                inQuote = false
                return false
            }
            if ch == "\"" {
                inQuote.toggle()
                return false
            }
            return inQuote
        }
    }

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
        var quoteTracker = QuoteTracker()

        for para in paragraphs {
            totalChars += para.count
            // 逐段重置引号状态，防止单段未闭合引号污染后续整篇对白占比。
            quoteTracker.resetParagraph()
            for ch in para {
                if quoteTracker.consume(ch) {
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

    private static let exemplarPrefixRegex = try? Regex(#"^(\[\d+\]|\d+[\.、\)]|[-•])\s*"#)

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
            let cleaned = exemplarPrefixRegex.map { line.replacing($0, with: "") } ?? line
            return String(cleaned.prefix(140))
        }
    }
}

/// 本书文风档案：保存仿写模板、笔记与代表性示范节选。
struct StyleDistillation: Codable, Hashable {
    var styleTemplate: String
    var styleNotes: String
    var centroidExemplar: CorpusEntry?
    var exemplars: [CorpusEntry]
    /// 全书对白占比基线（0.0–1.0），用于筛选范例与纠正尾段对白过多。
    var baselineDialogueRatio: Double?

    var isEmpty: Bool {
        styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && styleNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && centroidExemplar == nil
            && exemplars.isEmpty
    }

    init(
        styleTemplate: String = "",
        styleNotes: String = "",
        centroidExemplar: CorpusEntry? = nil,
        exemplars: [CorpusEntry] = [],
        baselineDialogueRatio: Double? = nil
    ) {
        self.styleTemplate = styleTemplate
        self.styleNotes = styleNotes
        self.centroidExemplar = centroidExemplar
        self.exemplars = exemplars
        self.baselineDialogueRatio = baselineDialogueRatio
    }
}
