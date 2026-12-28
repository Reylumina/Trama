import CoreContextKit
import CoreModelKit
import CoreRecallKit
import Foundation
import Testing

@Suite("CoreRecallKit 提示词装配", .tags(.recall))
struct CoreRecallPromptBuilderTests {
    private static let shortManuscript = """
    第一章 起点
    短正文里的风很轻，灯还亮着。
    """

    @Test("静态前缀顺序与全量模式")
    func staticPrefixAndWholeMode() {
        var config = MusePromptConfig()
        config.globalPreset = "GLOBAL-PRESET"
        config.aiFlavorRules = "FLAVOR-RULES"
        config.skills = [Skill(name: "SKILL-NAME", content: "SKILL-BODY", enabled: true)]
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: Self.shortManuscript,
            messages: [],
            config: config,
            projectID: "p-short",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        #expect(prepared.mode == .wholeManuscript)
        #expect(prepared.tools.isEmpty)
        #expect(prepared.recallBudgetTokens == 0)
        #expect(prepared.deliveredParagraphNumbers.isEmpty)
        let all = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(all.contains("短正文里的风很轻"))
        let prefix = prepared.frozenSystemPrefix
        let order = ["GLOBAL-PRESET", "SKILL-NAME", "FLAVOR-RULES"]
        let ranges = order.compactMap { prefix.range(of: $0)?.lowerBound }
        #expect(ranges.count == order.count)
        #expect(ranges == ranges.sorted())

        var forcedWhole = snapshot
        forcedWhole.bodyPromptSendWhole = true
        let preparedWhole = MusePromptBuilder.prepare(forcedWhole)
        #expect(preparedWhole.mode == .wholeManuscript)
    }

    @Test("长文工具模式：弱命中时不注入预检段落并保留历史")
    func longToolModeWeakPrefetch() {
        var config = MusePromptConfig()
        config.enableRecallTools = true
        config.providerSupportsTools = true
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写风从山谷穿过、灯影摇动旧窗的场景"),
            manuscript: Self.makeLongManuscript(),
            messages: [],
            config: config,
            projectID: "p-long-tool",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        #expect(prepared.mode == .longTool)
        #expect(prepared.tools.map(\.name) == [
            MuseRecallTools.searchManuscriptName,
            MuseRecallTools.readManuscriptName,
            MuseRecallTools.restoreTurnName,
        ])
        #expect(!prepared.toolManuscript.isEmpty)
        #expect(prepared.toolIndex != nil)
        #expect(prepared.recallPassageCount == 0)
        #expect(prepared.deliveredParagraphNumbers.contains(45))

        let text = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(text.contains("全书章节目录"))
        #expect(!text.contains("首轮高关联完整段落预检"))
        #expect(!text.contains("首轮预检未命中"))
        #expect(text.contains("当前正文尾段"))
        #expect(text.contains(MusePromptBuilder.toolInstruction))
        #expect(!text.contains("list_chapters") && !text.contains("grep_manuscript") && !text.contains("find_passages"))
        #expect(prepared.estimatedInputTokens <= 16_000)

        var historySnapshot = snapshot
        historySnapshot.messages = [
            ChatMessage(role: .user, content: "早期用户指令"),
            ChatMessage(role: .assistant, content: "早期助手回复"),
        ]
        #expect(MusePromptBuilder.prepare(historySnapshot).toolHistory.map(\.content) == ["早期用户指令", "早期助手回复"])
    }

    @Test("长文工具模式：强命中时注入首轮预检段落并标记已读")
    func longToolModeStrongPrefetch() {
        var config = MusePromptConfig()
        config.enableRecallTools = true
        config.providerSupportsTools = true
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写“铜钥匙藏在旧钟楼”的场景"),
            manuscript: Self.makeStrongRecallLongManuscript(),
            messages: [],
            config: config,
            projectID: "p-long-tool-strong",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        #expect(prepared.mode == .longTool)
        #expect(prepared.recallPassageCount > 0)
        let text = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(text.contains("首轮高关联完整段落预检"))
        #expect(!text.contains("首轮预检未命中"))
        #expect(prepared.deliveredParagraphNumbers.contains(5))
        #expect(prepared.deliveredParagraphNumbers.contains(45))
        #expect(prepared.estimatedInputTokens <= 16_000)
    }

    @Test("长文保底模式与非流式自动降级")
    func longFallbackAndNonStreamingDowngrade() {
        var toolConfig = MusePromptConfig()
        toolConfig.enableRecallTools = true
        toolConfig.providerSupportsTools = true
        let weakSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写风从山谷穿过、灯影摇动旧窗的场景"),
            manuscript: Self.makeLongManuscript(),
            messages: [],
            config: toolConfig,
            projectID: "p-long-tool",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let toolPrepared = MusePromptBuilder.prepare(weakSnapshot)

        var fallbackSnapshot = weakSnapshot
        fallbackSnapshot.config.enableRecallTools = false
        fallbackSnapshot.projectID = "p-long-fallback"
        let fallbackPrepared = MusePromptBuilder.prepare(fallbackSnapshot)
        #expect(fallbackPrepared.mode == .longFallback)
        #expect(fallbackPrepared.tools.isEmpty)
        #expect(fallbackPrepared.recallBudgetTokens > 0)
        #expect(fallbackPrepared.recallBudgetTokens <= 12_000)
        #expect(fallbackPrepared.recallBudgetTokens > toolPrepared.recallBudgetTokens)
        #expect(fallbackPrepared.recallPassageCount > 0)
        let fallbackText = fallbackPrepared.messages.map(\.content).joined(separator: "\n")
        #expect(fallbackText.contains("高预算段落级完整召回"))
        #expect(fallbackText.contains("【第 1 章 · 长夜（第"))
        #expect(fallbackText.contains("当前正文尾段"))
        #expect(fallbackPrepared.deliveredParagraphNumbers.contains(45))
        #expect(fallbackPrepared.estimatedInputTokens <= 16_000)

        var nonStreaming = weakSnapshot
        nonStreaming.streamingEnabled = false
        #expect(MusePromptBuilder.prepare(nonStreaming).mode == .longFallback)
    }

    @Test("剩余预算模型与尾段优先")
    func remainderBudgetModel() {
        var toolConfig = MusePromptConfig()
        toolConfig.enableRecallTools = true
        toolConfig.providerSupportsTools = true
        var fallbackConfig = toolConfig
        fallbackConfig.enableRecallTools = false
        let manuscript = Self.makeLongManuscript()

        let highToolSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            config: toolConfig,
            projectID: "p-budget-tool-cap",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 200_000,
            streamingEnabled: true
        )
        #expect(MusePromptBuilder.prepare(highToolSnapshot).recallBudgetTokens == 3_200)

        var highFallbackSnapshot = highToolSnapshot
        highFallbackSnapshot.config = fallbackConfig
        highFallbackSnapshot.projectID = "p-budget-fallback-cap"
        let highFallbackPrepared = MusePromptBuilder.prepare(highFallbackSnapshot)
        #expect(highFallbackPrepared.mode == .longFallback)
        #expect(highFallbackPrepared.recallBudgetTokens == 12_000)

        let tightSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            config: toolConfig,
            projectID: "p-budget-tail-first",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 4_000,
            streamingEnabled: true
        )
        let tightPrepared = MusePromptBuilder.prepare(tightSnapshot)
        #expect(tightPrepared.mode == .longTool)
        #expect(tightPrepared.recallBudgetTokens == 0)
        #expect(tightPrepared.messages.map(\.content).joined(separator: "\n").contains("当前正文尾段"))
        #expect(tightPrepared.estimatedInputTokens <= 4_000)
    }

    @Test("formatRecalledPassages 为同章间隔输出省略标记并跳过跨章")
    func omissionMarkerFormatting() {
        let first = RecalledPassage(id: "1-1-2", chapterNumber: 1, chapterTitle: "分隔", startParagraph: 1, endParagraph: 2, text: "第一段\n\n第二段", score: 1, estimatedTokens: 20)
        let rangedNext = RecalledPassage(id: "1-5-6", chapterNumber: 1, chapterTitle: "分隔", startParagraph: 5, endParagraph: 6, text: "第五段\n\n第六段", score: 1, estimatedTokens: 20)
        let adjacentNext = RecalledPassage(id: "1-4-5", chapterNumber: 1, chapterTitle: "分隔", startParagraph: 4, endParagraph: 5, text: "第四段\n\n第五段", score: 1, estimatedTokens: 20)
        let otherChapter = RecalledPassage(id: "2-8-9", chapterNumber: 2, chapterTitle: "后章", startParagraph: 8, endParagraph: 9, text: "第八段\n\n第九段", score: 1, estimatedTokens: 20)

        let rangeTool = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 4, enableTools: true)
        let rangeFallback = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 4, enableTools: false)
        let singleTool = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 3, enableTools: true)
        let singleFallback = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 3, enableTools: false)

        #expect(rangeTool.contains("第 3–4 段") && rangeTool.contains(MuseRecallTools.readManuscriptName))
        #expect(rangeFallback.contains("第 3–4 段") && !rangeFallback.contains(MuseRecallTools.readManuscriptName))
        #expect(singleTool.contains("第 3 段") && !singleTool.contains("–"))
        #expect(singleFallback.contains("第 3 段") && !singleFallback.contains(MuseRecallTools.readManuscriptName))

        #expect(MusePromptBuilder.formatRecalledPassages([first, rangedNext], enableTools: true).contains(rangeTool))
        #expect(MusePromptBuilder.formatRecalledPassages([first, rangedNext], enableTools: false).contains(rangeFallback))
        #expect(MusePromptBuilder.formatRecalledPassages([first, adjacentNext], enableTools: true).contains(singleTool))
        #expect(MusePromptBuilder.formatRecalledPassages([first, adjacentNext], enableTools: false).contains(singleFallback))
        #expect(!MusePromptBuilder.formatRecalledPassages([first, otherChapter], enableTools: true).contains("此处省略"))
    }

    @Test("端到端装配中的省略标记不会误标已读段号")
    func omissionMarkersInPreparedPrompt() {
        var toolConfig = MusePromptConfig()
        toolConfig.enableRecallTools = true
        toolConfig.providerSupportsTools = true
        let expectedRangeToolMarker = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 4, enableTools: true)
        let expectedRangeFallbackMarker = MusePromptBuilder.omissionMarker(startParagraph: 3, endParagraph: 4, enableTools: false)

        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写“铜钥匙”的场景"),
            manuscript: Self.makeOmissionMarkerManuscript(),
            messages: [],
            config: toolConfig,
            projectID: "p-omission-tool",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 300,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let toolPrepared = MusePromptBuilder.prepare(snapshot)
        #expect(toolPrepared.mode == .longTool)
        #expect(toolPrepared.messages.map(\.content).joined(separator: "\n").contains(expectedRangeToolMarker))
        #expect(!toolPrepared.deliveredParagraphNumbers.contains(3))
        #expect(!toolPrepared.deliveredParagraphNumbers.contains(4))

        var fallbackSnapshot = snapshot
        fallbackSnapshot.config.enableRecallTools = false
        fallbackSnapshot.projectID = "p-omission-fallback"
        let fallbackPrepared = MusePromptBuilder.prepare(fallbackSnapshot)
        #expect(fallbackPrepared.mode == .longFallback)
        let fallbackText = fallbackPrepared.messages.map(\.content).joined(separator: "\n")
        #expect(fallbackText.contains(expectedRangeFallbackMarker))
        #expect(!fallbackText.contains(MuseRecallTools.readManuscriptName))
        #expect(!fallbackPrepared.deliveredParagraphNumbers.contains(3))
        #expect(!fallbackPrepared.deliveredParagraphNumbers.contains(4))
    }

    @Test("严格正文范围控制")
    func strictBodyRange() {
        var config = MusePromptConfig()
        config.enableRecallTools = true
        config.providerSupportsTools = true
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: Self.makeLongManuscript(),
            messages: [],
            config: config,
            projectID: "p-strict-body-range",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 200_000,
            streamingEnabled: true
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        #expect(prepared.mode == .longTool)
        #expect(prepared.tools.count == 3)
        let text = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(!text.contains("第1段："))
        #expect(text.contains("第45段："))

        var wholeSnapshot = snapshot
        wholeSnapshot.bodyPromptSendWhole = true
        let wholePrepared = MusePromptBuilder.prepare(wholeSnapshot)
        #expect(wholePrepared.mode == .wholeManuscript)
        #expect(wholePrepared.messages.map(\.content).joined(separator: "\n").contains("第1段："))
    }

    @Test("历史裁剪与消息模式")
    func historyAndMessageModes() {
        var config = MusePromptConfig()
        config.globalPreset = ""
        config.aiFlavorRules = ""
        config.skills = []
        config.enableRecallTools = false
        var messages: [ChatMessage] = []
        for index in 0..<24 {
            let long = String(repeating: "旧对话内容第\(index)轮。", count: 20)
            messages.append(ChatMessage(role: .user, content: long))
            messages.append(ChatMessage(role: .assistant, content: long))
        }
        messages.append(ChatMessage(role: .user, content: "最近一轮用户指令"))
        messages.append(ChatMessage(role: .assistant, content: "最近一轮助手回复"))

        let historyBudget = 12_000
        let rawHistoryTokens = TokenEstimator.estimate(
            messages: PromptPrimitives.llmMessages(from: messages, reasoningPolicy: config.reasoningContextPolicy)
        )
        #expect(rawHistoryTokens + 4_000 > historyBudget)

        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "基于最近对话继续"),
            manuscript: Self.makeLongManuscript(),
            messages: messages,
            config: config,
            projectID: "p-history",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: historyBudget
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        #expect(prepared.omittedHistoryMessages > 0)
        let historyText = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(historyText.contains("最近一轮用户指令"))
        #expect(historyText.contains("最近一轮助手回复"))
        #expect(prepared.estimatedInputTokens <= historyBudget)

        let summaryMessage = ChatMessage(role: .user, content: "原始长内容不应发送", contextMode: .summaryOnly, prunedSummary: "这是前情摘要")
        let excludedMessage = ChatMessage(role: .assistant, content: "排除内容不应发送", contextMode: .excluded)
        let modeSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续"),
            manuscript: Self.shortManuscript,
            messages: [summaryMessage, excludedMessage],
            config: config,
            projectID: "p-mode",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000
        )
        let modeText = MusePromptBuilder.prepare(modeSnapshot).messages.map(\.content).joined(separator: "\n")
        #expect(modeText.contains("[前情摘要：这是前情摘要]"))
        #expect(!modeText.contains("原始长内容不应发送"))
        #expect(!modeText.contains("排除内容不应发送"))

        let withReasoning = PromptPrimitives.llmMessages(
            from: [ChatMessage(role: .assistant, content: "回答")],
            reasoningPolicy: .none
        )
        #expect(withReasoning.first?.reasoningContent == nil)
    }

    @Test("历史 ReFold 边界推进与稳定性")
    func historyReFoldBoundary() throws {
        let body = String(repeating: "旧对话内容。", count: 20)
        var messages: [ChatMessage] = []
        for index in 0..<16 {
            messages.append(ChatMessage(role: .user, content: "第\(index)轮用户：" + body))
            messages.append(ChatMessage(role: .assistant, content: "第\(index)轮助手：" + body))
        }
        var config = MusePromptConfig()
        config.globalPreset = ""
        config.aiFlavorRules = ""
        config.skills = []
        config.enableRecallTools = false
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: Self.makeLongManuscript(),
            messages: messages,
            config: config,
            projectID: "p-refold-history",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 8_000
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        let boundary = try #require(prepared.updatedReFoldBoundary)
        let historyText = prepared.messages.map(\.content).joined(separator: "\n")
        #expect(boundary.boundaryTurnIndex > 0)
        #expect(boundary.boundaryTurnIndex % boundary.stride == 0)
        #expect(prepared.omittedHistoryMessages == boundary.boundaryTurnIndex)
        #expect(historyText.contains("已滑出窗口步骤 #0-"))
        #expect(historyText.contains("第15轮助手："))
        #expect(!historyText.contains("第0轮用户："))

        var nextSnapshot = snapshot
        nextSnapshot.reFoldBoundary = boundary
        nextSnapshot.messages.append(ChatMessage(role: .user, content: "补一句"))
        nextSnapshot.messages.append(ChatMessage(role: .assistant, content: "收到"))
        #expect(MusePromptBuilder.prepare(nextSnapshot).updatedReFoldBoundary?.boundaryTurnIndex == boundary.boundaryTurnIndex)
    }

    @Test("选区改写提示词装配")
    func rewritePrompt() {
        let manuscript = "前文衔接内容。待改写的原句。后文衔接内容。"
        let range = (manuscript as NSString).range(of: "待改写的原句")
        var config = MusePromptConfig()
        config.globalPreset = "REWRITE-PRESET"
        config.aiFlavorRules = "REWRITE-FLAVOR"
        config.skills = [Skill(name: "REWRITE-SKILL", content: "SKILL-CONTENT", enabled: true)]
        let messages = MusePromptBuilder.buildRewritePrompt(
            manuscript: manuscript,
            range: range,
            selection: "待改写的原句",
            instruction: "更克制",
            config: config
        )
        #expect(messages.count == 2)
        let system = messages.first?.content ?? ""
        let user = messages.last?.content ?? ""
        #expect(system.contains("REWRITE-PRESET") && system.contains("REWRITE-FLAVOR"))
        #expect(system.contains("REWRITE-SKILL"))
        #expect(user.contains("前文衔接内容") && user.contains("后文衔接内容"))
        #expect(user.contains("待改写的原句") && user.contains("更克制"))
    }

    @Test("全量超预算裁剪重试")
    func retryAfterTrimming() throws {
        let manuscript = "第一章 长章\n" + String(repeating: "风从山谷穿过，灯影摇动旧窗。", count: 700)
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            config: MusePromptConfig(),
            projectID: "p-retry",
            bodyPromptSendWhole: true,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 6_000
        )
        let result = try MusePromptBuilder.retryAfterTrimming(snapshot)
        let prepared: MusePreparedPrompt? = if case .prepared(let value) = result { value } else { nil }
        let unwrapped = try #require(prepared, "全量超预算时应能通过裁剪正文末尾重试成功")
        #expect(unwrapped.estimatedInputTokens <= 6_000)
        #expect(unwrapped.messages.map(\.content).joined(separator: "\n").contains("风从山谷穿过"))
    }

    private static func makeLongManuscript() -> String {
        let paragraphs = (1...45).map { number -> String in
            "第\(number)段：" + String(repeating: "风从山谷穿过，灯影摇动旧窗。", count: 10)
        }
        return "第一章 长夜\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeOmissionMarkerManuscript() -> String {
        var paragraphs: [String] = [
            "第一场开头：铜钥匙放在石桌上。",
            "第一场尾声：雨声落在檐下。",
            "…………",
            "第二场过门：屋里没有点灯。",
            "第二场前句：木门被风吹动。",
            "第二场中心：铜钥匙挂在旧门边。",
            "第二场尾声：脚步声渐渐远了。",
        ]
        let fillers = [
            "远山被薄雾遮住。",
            "檐下滴水声渐密。",
            "长廊尽头灯影摇晃。",
            "石阶上积着薄薄的水。",
        ]
        for number in 1...20 {
            paragraphs.append("附记第\(number)行：" + fillers[(number - 1) % fillers.count])
        }
        return "第一章 分隔\n" + paragraphs.joined(separator: "\n\n")
    }

    private static func makeStrongRecallLongManuscript() -> String {
        let filler = String(repeating: "风从山谷穿过，灯影摇动旧窗。", count: 10)
        let paragraphs = (1...45).map { number -> String in
            if number == 5 {
                return "第5段：铜钥匙藏在旧钟楼的门楣下，雨水顺着砖缝滴落。" + filler
            }
            return "第\(number)段：" + filler
        }
        return "第一章 长夜\n" + paragraphs.joined(separator: "\n\n")
    }
}
