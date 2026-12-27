import CoreTextKit
import CoreContextKit
import CoreTextKit
import CoreModelKit
import CoreTextKit
import Foundation
import CoreTextKit
import CoreRecallKit

/// 灵感提示词的静态前缀、改写模板、召回段落格式化与消息规范化辅助方法。
extension MusePromptBuilder {

    static let toolInstruction = """
    【只读工具使用说明｜最多 \(MuseRecallTools.maxStepsPerTurn) 轮】
    正文工具只读取续写锚点之前的正文；对话恢复工具用于核对已被折叠的早期步骤：
    1. 定位用 \(MuseRecallTools.searchManuscriptName)(query, regex?, case_sensitive?, chapter?, expand?)：精确优先，默认精确字面匹配，空格分隔多词要求同段共现；精确零命中会自动从限定章扩大到全书，再降级为 BM25F 与短语词法检索。默认最多 8 条，expand=true 展开至 16 条。
    2. 精读用 \(MuseRecallTools.readManuscriptName)(paragraph?, before?, after?, chapter?, start_paragraph?, max_paragraphs?)：用 paragraph 围绕命中段连续读取，或用 chapter 从章首/指定段号整章读取；只按整段边界截断，已展示段落自动折叠不重复输出。
    3. 回看用 \(MuseRecallTools.restoreTurnName)(step_range)：仅当需要核对已被 ReFold 折叠的早期对话步骤时，按步骤编号或闭区间无损复原原文，结果直接追加于上下文末尾。
    4. 命中后必须用 \(MuseRecallTools.readManuscriptName) 拉取连续原文，不得仅凭检索摘要猜测情节、人物与细节。可在同一轮并行发起多个互不依赖的调用，最多 \(MuseRecallTools.maxStepsPerTurn) 轮；无需检索时直接写作，完成后不要复述工具原始输出。
    """

    static let fallbackInstruction = """
    【长文保底召回说明】
    本轮未启用原生工具。以上章节目录、完整段落召回与当前正文尾段已按预算装配；若未命中需要的前情，依靠已有召回与尾段保持连贯，不得编造未提供的事实。
    """

    // MARK: - 静态前缀

    static func staticSystemPrefix(
        settings: AppSettings,
        leading: String? = nil
    ) -> String {
        var parts: [String] = []
        if let leading = leading?.trimmingCharacters(in: .whitespacesAndNewlines),
           !leading.isEmpty {
            parts.append(leading)
        }
        let preset = settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty {
            parts.append(settings.globalPreset)
        }
        for skill in settings.skills where skill.enabled
            && !skill.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(PromptLibrary.render(PromptLibrary.skillBlockTemplate, [
                "技能名": skill.name,
                "技能内容": skill.content,
            ]))
        }
        let flavor = settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !flavor.isEmpty {
            parts.append(PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                "aiFlavorRules": settings.aiFlavorRules,
            ]))
        }
        return parts.joined(separator: "\n\n")
    }

    static func tailPresetAnchor(settings: AppSettings) -> String? {
        guard settings.reinforceStyleAtTail else { return nil }
        let preset = settings.globalPreset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preset.isEmpty else { return nil }
        return "【本轮执行预设（尾部锚定）】\n\(preset)"
    }

    // MARK: - 选区改写

    /// 构建选区改写提示词：注入前后文衔接、全局预设、技能与去 AI 味规范。
    static func buildRewritePrompt(
        manuscript: String,
        range: NSRange,
        selection: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        let system = staticSystemPrefix(
            settings: settings,
            leading: PromptLibrary.rewriteBaseInstruction
        )
        let nsManuscript = manuscript as NSString
        let rawStart = max(0, min(range.location, nsManuscript.length))
        let safeStart = rawStart < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawStart).location
            : rawStart
        let rawEnd = safeStart + min(nsManuscript.length - safeStart, max(0, range.length))
        let safeEnd = rawEnd < nsManuscript.length
            ? nsManuscript.rangeOfComposedCharacterSequence(at: rawEnd).location
            : rawEnd
        let beforeContext = UTF16Boundary.codePointTail(
            nsManuscript.substring(to: safeStart),
            limit: 500
        )
        let afterContext = String(nsManuscript.substring(from: safeEnd).prefix(300))
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)

        var userSections: [String] = []
        if !beforeContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【上文衔接（仅供衔接，勿重复输出）】\n\(beforeContext)")
        }
        userSections.append("【待改写片段】\n\(selection)")
        if !afterContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【下文衔接（仅供衔接，勿重复输出）】\n\(afterContext)")
        }
        let finalRequirement = cleanInstruction.isEmpty
            ? "保留原意和人物视角，让文字更自然、更有画面感。"
            : cleanInstruction
        userSections.append("【改写要求】\n\(finalRequirement)")

        return [
            .system(system),
            .user(userSections.joined(separator: "\n\n")),
        ]
    }

    // MARK: - 召回格式化

    static func formatRecallSection(
        passages: [RecalledPassage],
        enableTools: Bool
    ) -> String {
        let formattedPassages = formatRecalledPassages(passages, enableTools: enableTools)
        if enableTools {
            return passages.isEmpty
                ? ""
                : "【首轮高关联完整段落预检｜按需继续精读】\n\n" + formattedPassages
        }
        if passages.isEmpty {
            return "【高预算段落级完整召回｜连续原文块】\n\n未命中明显的完整召回段落；请以章节目录与当前正文尾段为准。"
        }
        return "【高预算段落级完整召回｜连续原文块】\n\n" + formattedPassages
    }

    static func formatRecalledPassages(
        _ passages: [RecalledPassage],
        enableTools: Bool
    ) -> String {
        guard !passages.isEmpty else { return "" }
        var blocks: [String] = []
        blocks.reserveCapacity(passages.count * 2)
        var previous: RecalledPassage?
        for passage in passages {
            if let prev = previous, prev.chapterNumber == passage.chapterNumber {
                let omittedStart = prev.endParagraph + 1
                let omittedEnd = passage.startParagraph - 1
                if omittedStart <= omittedEnd {
                    blocks.append(omissionMarker(
                        startParagraph: omittedStart,
                        endParagraph: omittedEnd,
                        enableTools: enableTools
                    ))
                }
            }
            blocks.append(passage.formatted)
            previous = passage
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func omissionMarker(
        startParagraph: Int,
        endParagraph: Int,
        enableTools: Bool
    ) -> String {
        let count = endParagraph - startParagraph + 1
        let rangeLabel = count == 1
            ? "第 \(startParagraph) 段"
            : "第 \(startParagraph)–\(endParagraph) 段（共 \(count) 段）"
        if enableTools {
            return "[此处省略\(rangeLabel)；涉及中间情节请调用 \(MuseRecallTools.readManuscriptName) 读取]"
        }
        return "[此处省略\(rangeLabel)，未提供中间原文，不得脑补]"
    }

    // MARK: - 估算、截断与消息合并

    static func estimateStatic(
        prefix: String,
        instruction: String,
        continuationFragment: String?
    ) -> Int {
        var messages: [LLMMessage] = []
        if !prefix.isEmpty { messages.append(.system(prefix)) }
        if !instruction.isEmpty { messages.append(.user(instruction)) }
        if let fragment = continuationFragment, !fragment.isEmpty {
            messages.append(.assistant(UTF16Boundary.codePointTail(fragment, limit: 2_000)))
            messages.append(.user(PromptLibrary.continueLastFragmentInstruction))
        }
        return TokenEstimator.estimate(messages: messages)
    }

    static func buildRecallQuery(
        instruction: String,
        continuationFragment: String?,
        tailText: String
    ) -> String {
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanInstruction.isEmpty { return cleanInstruction }
        if let fragment = continuationFragment?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fragment.isEmpty {
            return UTF16Boundary.codePointTail(fragment, limit: 1_000)
        }
        return UTF16Boundary.codePointTail(tailText, limit: 1_000)
    }

    static func trimLines(_ text: String, maxTokens: Int) -> String {
        let safeBudget = max(1, maxTokens)
        guard TokenEstimator.estimate(text) > safeBudget else { return text }
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first else { return "" }
        let firstTokens = TokenEstimator.estimate(first)
        if firstTokens > safeBudget {
            return TokenEstimator.trimTail(first, toTokens: safeBudget)
        }
        let truncationLine = "…（章节目录已按上下文预算截断）"
        let reserve = TokenEstimator.estimate(truncationLine)
        var usedTokens = firstTokens
        var kept: [String] = [first]
        for line in lines.dropFirst() {
            let lineTokens = TokenEstimator.estimate(line)
            if usedTokens + lineTokens + reserve <= safeBudget {
                kept.append(line)
                usedTokens += lineTokens
            } else {
                kept.append(truncationLine)
                break
            }
        }
        return kept.joined(separator: "\n")
    }

    static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for message in messages {
            guard message.role != .system,
                  var last = result.last,
                  last.role == message.role,
                  message.toolCalls == nil,
                  last.toolCalls == nil else {
                result.append(message)
                continue
            }
            if last.content.isEmpty {
                last.content = message.content
            } else if !message.content.isEmpty {
                last.content += "\n\n" + message.content
            }
            result[result.count - 1] = last
        }
        return result
    }
}
