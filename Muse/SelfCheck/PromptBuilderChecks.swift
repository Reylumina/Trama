#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreRecallKit
import Foundation

enum PromptBuilderChecks {
    private static let shortManuscript = """
    第一章 起点
    短正文里的风很轻，灯还亮着。
    """

    @MainActor
    static func registerAll() {
        SelfCheckRunner.check("promptBuilder.staticPrefixAndWholeMode") {
            try checkStaticPrefixAndWholeMode()
            return "静态前缀顺序与全量模式通过"
        }
        SelfCheckRunner.check("promptBuilder.longModes") {
            try checkLongModes()
            return "长文工具模式与保底模式通过"
        }
        SelfCheckRunner.check("promptBuilder.remainderBudgetModel") {
            try checkRemainderBudgetModel()
            return "剩余预算模型与尾段优先通过"
        }
        SelfCheckRunner.check("promptBuilder.omissionMarkers") {
            try checkOmissionMarkers()
            return "同章省略标记与已读段号过滤通过"
        }
        SelfCheckRunner.check("promptBuilder.strictBodyRange") {
            try checkStrictBodyRange()
            return "严格正文范围控制通过"
        }
        SelfCheckRunner.check("promptBuilder.historyAndMessageModes") {
            try checkHistoryAndMessageModes()
            return "历史裁剪与消息模式通过"
        }
        SelfCheckRunner.check("promptBuilder.historyReFoldBoundary") {
            try checkHistoryReFoldBoundary()
            return "历史 ReFold 边界推进与稳定性通过"
        }
        SelfCheckRunner.check("promptBuilder.rewritePrompt") {
            try checkRewritePrompt()
            return "选区改写提示词装配通过"
        }
        SelfCheckRunner.check("promptBuilder.retryAfterTrimming") {
            try checkRetryAfterTrimming()
            return "全量超预算裁剪重试通过"
        }
    }

    private static func checkStaticPrefixAndWholeMode() throws {
        var settings = AppSettings()
        settings.globalPreset = "GLOBAL-PRESET"
        settings.aiFlavorRules = "FLAVOR-RULES"
        settings.skills = [Skill(name: "SKILL-NAME", content: "SKILL-BODY", enabled: true)]
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: shortManuscript,
            messages: [],
            settings: settings,
            projectID: "p-short",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        try SelfCheckRunner.expectEqual(prepared.mode, .wholeManuscript, "短文应走全量模式")
        try SelfCheckRunner.expect(prepared.tools.isEmpty, "全量模式不应声明工具")
        try SelfCheckRunner.expectEqual(prepared.recallBudgetTokens, 0, "全量模式不应分配召回预算")
        try SelfCheckRunner.expect(prepared.deliveredParagraphNumbers.isEmpty, "全量模式不应预设已读段号")
        let all = prepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(all.contains("短正文里的风很轻"), "全量模式应发送完整正文")
        let prefix = prepared.frozenSystemPrefix
        let order = ["GLOBAL-PRESET", "SKILL-NAME", "FLAVOR-RULES"]
        let ranges = order.compactMap { prefix.range(of: $0)?.lowerBound }
        try SelfCheckRunner.expectEqual(ranges.count, order.count, "静态前缀应包含全局预设、技能、去 AI 味规则")
        try SelfCheckRunner.expectEqual(ranges, ranges.sorted(), "静态前缀顺序应为预设 → 技能 → 去 AI 味")

        var forcedWhole = snapshot
        forcedWhole.bodyPromptSendWhole = true
        let preparedWhole = MusePromptBuilder.prepare(forcedWhole)
        try SelfCheckRunner.expectEqual(preparedWhole.mode, .wholeManuscript, "bodyPromptSendWhole 应强制全量模式")
    }

    private static func checkLongModes() throws {
        let weakManuscript = makeLongManuscript()
        var settings = AppSettings()
        settings.enableRecallTools = true
        let weakToolSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写风从山谷穿过、灯影摇动旧窗的场景"),
            manuscript: weakManuscript,
            messages: [],
            settings: settings,
            projectID: "p-long-tool",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let weakPrepared = MusePromptBuilder.prepare(weakToolSnapshot)
        try SelfCheckRunner.expectEqual(weakPrepared.mode, .longTool, "长文且工具可用时应走工具模式")
        try SelfCheckRunner.expectEqual(weakPrepared.tools.map(\.name), [
            MuseRecallTools.searchManuscriptName,
            MuseRecallTools.readManuscriptName,
            MuseRecallTools.restoreTurnName,
        ], "工具模式应声明 search_manuscript、read_manuscript 与 restore_turn")
        try SelfCheckRunner.expectEqual(weakPrepared.tools.count, 3, "工具模式应声明 3 个工具")
        try SelfCheckRunner.expectEqual(MuseRecallTools.maxStepsPerTurn, 6, "工具轮次上限应为 6")
        try SelfCheckRunner.expect(!weakPrepared.toolManuscript.isEmpty, "工具模式应携带可精读的书稿快照")
        try SelfCheckRunner.expect(weakPrepared.toolIndex != nil, "工具模式应携带复用的召回索引")
        try SelfCheckRunner.expectEqual(weakPrepared.recallPassageCount, 0, "弱预检在工具模式下应返回空数组")
        try SelfCheckRunner.expect(
            weakPrepared.deliveredParagraphNumbers.contains(45),
            "工具模式初始已读集合应包含尾段覆盖的末段 P45"
        )
        let weakToolText = weakPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(weakToolText.contains("全书章节目录"), "工具模式应注入全书章节目录")
        try SelfCheckRunner.expect(!weakToolText.contains("首轮高关联完整段落预检"), "弱预检空结果时不应注入预检标题")
        try SelfCheckRunner.expect(!weakToolText.contains("首轮预检未命中"), "弱预检空结果时不应注入占位废话")
        try SelfCheckRunner.expect(weakToolText.contains("当前正文尾段"), "工具模式应注入当前正文尾段")
        var toolHistorySnapshot = weakToolSnapshot
        toolHistorySnapshot.messages = [
            ChatMessage(role: .user, content: "早期用户指令"),
            ChatMessage(role: .assistant, content: "早期助手回复"),
        ]
        let toolHistoryPrepared = MusePromptBuilder.prepare(toolHistorySnapshot)
        try SelfCheckRunner.expectEqual(
            toolHistoryPrepared.toolHistory.map(\.content),
            ["早期用户指令", "早期助手回复"],
            "工具模式应透传完整历史供 restore_turn 复原"
        )
        try SelfCheckRunner.expect(
            weakToolText.contains(MusePromptBuilder.toolInstruction)
                && weakToolText.contains(MuseRecallTools.searchManuscriptName)
                && weakToolText.contains(MuseRecallTools.readManuscriptName)
                && weakToolText.contains(MuseRecallTools.restoreTurnName),
            "工具模式应注入完整只读工具说明并包含三个工具名"
        )
        try SelfCheckRunner.expect(
            !weakToolText.contains("list_chapters")
                && !weakToolText.contains("grep_manuscript")
                && !weakToolText.contains("find_passages")
                && !weakToolText.contains("read_around")
                && !weakToolText.contains("read_chapter"),
            "工具说明不应残留已移除的旧工具名"
        )
        try SelfCheckRunner.expect(weakPrepared.estimatedInputTokens <= 16_000, "工具模式应遵守输入预算，实际 \(weakPrepared.estimatedInputTokens)")

        let strongSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写“铜钥匙藏在旧钟楼”的场景"),
            manuscript: makeStrongRecallLongManuscript(),
            messages: [],
            settings: settings,
            projectID: "p-long-tool-strong",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let strongPrepared = MusePromptBuilder.prepare(strongSnapshot)
        try SelfCheckRunner.expectEqual(strongPrepared.mode, .longTool, "强预检场景应走工具模式")
        try SelfCheckRunner.expect(strongPrepared.recallPassageCount > 0, "强预检应注入高分完整段落")
        let strongToolText = strongPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(strongToolText.contains("首轮高关联完整段落预检"), "强预检应注入首轮完整段落块")
        try SelfCheckRunner.expect(!strongToolText.contains("首轮预检未命中"), "强预检不应出现空结果占位")
        try SelfCheckRunner.expect(
            strongPrepared.deliveredParagraphNumbers.contains(5),
            "初始已读集合应包含预检实际注入的 P5"
        )
        try SelfCheckRunner.expect(
            strongPrepared.deliveredParagraphNumbers.contains(45),
            "初始已读集合应包含尾段覆盖的 P45"
        )
        try SelfCheckRunner.expect(
            strongPrepared.estimatedInputTokens <= 16_000,
            "强预检工具模式应遵守输入预算，实际 \(strongPrepared.estimatedInputTokens)"
        )

        var fallbackSettings = settings
        fallbackSettings.enableRecallTools = false
        var fallbackSnapshot = weakToolSnapshot
        fallbackSnapshot.settings = fallbackSettings
        fallbackSnapshot.projectID = "p-long-fallback"
        let fallbackPrepared = MusePromptBuilder.prepare(fallbackSnapshot)
        try SelfCheckRunner.expectEqual(fallbackPrepared.mode, .longFallback, "关闭工具后长文应走保底模式")
        try SelfCheckRunner.expect(fallbackPrepared.tools.isEmpty, "保底模式不应声明工具")
        try SelfCheckRunner.expect(fallbackPrepared.recallBudgetTokens > 0, "保底模式应分配剩余动态预算给召回")
        try SelfCheckRunner.expect(fallbackPrepared.recallBudgetTokens <= 12_000, "保底召回不应超过 12000 上限，实际 \(fallbackPrepared.recallBudgetTokens)")
        try SelfCheckRunner.expect(fallbackPrepared.recallBudgetTokens > weakPrepared.recallBudgetTokens, "同预算下保底模式应比工具模式分配更多召回预算")
        try SelfCheckRunner.expect(fallbackPrepared.recallPassageCount > 0, "保底模式应注入完整召回段落")
        let fallbackText = fallbackPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(fallbackText.contains("高预算段落级完整召回"), "保底模式应包含完整召回段")
        try SelfCheckRunner.expect(fallbackText.contains("【第 1 章 · 长夜（第"), "保底模式应输出带位置标注的原文块")
        try SelfCheckRunner.expect(fallbackText.contains("当前正文尾段"), "保底模式应注入当前尾段")
        try SelfCheckRunner.expect(
            fallbackPrepared.deliveredParagraphNumbers.contains(45),
            "保底模式初始已读集合应包含尾段覆盖的 P45"
        )
        try SelfCheckRunner.expect(fallbackPrepared.estimatedInputTokens <= 16_000, "保底模式应遵守输入预算，实际 \(fallbackPrepared.estimatedInputTokens)")

        var nonStreaming = weakToolSnapshot
        nonStreaming.streamingEnabled = false
        let nonStreamingPrepared = MusePromptBuilder.prepare(nonStreaming)
        try SelfCheckRunner.expectEqual(nonStreamingPrepared.mode, .longFallback, "非流式请求应回退到保底模式")
    }

    private static func checkRemainderBudgetModel() throws {
        var toolSettings = AppSettings()
        toolSettings.enableRecallTools = true
        var fallbackSettings = toolSettings
        fallbackSettings.enableRecallTools = false
        let manuscript = makeLongManuscript()

        let highToolSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            settings: toolSettings,
            projectID: "p-budget-tool-cap",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 200_000,
            streamingEnabled: true
        )
        let highToolPrepared = MusePromptBuilder.prepare(highToolSnapshot)
        try SelfCheckRunner.expectEqual(highToolPrepared.mode, .longTool, "高预算工具场景应走 longTool")
        try SelfCheckRunner.expectEqual(
            highToolPrepared.recallBudgetTokens,
            3_200,
            "工具模式召回上限应为 3200"
        )

        var highFallbackSnapshot = highToolSnapshot
        highFallbackSnapshot.settings = fallbackSettings
        highFallbackSnapshot.projectID = "p-budget-fallback-cap"
        let highFallbackPrepared = MusePromptBuilder.prepare(highFallbackSnapshot)
        try SelfCheckRunner.expectEqual(highFallbackPrepared.mode, .longFallback, "高预算保底场景应走 longFallback")
        try SelfCheckRunner.expectEqual(
            highFallbackPrepared.recallBudgetTokens,
            12_000,
            "保底模式召回上限应为 12000"
        )

        let tightSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            settings: toolSettings,
            projectID: "p-budget-tail-first",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 4_000,
            streamingEnabled: true
        )
        let tightPrepared = MusePromptBuilder.prepare(tightSnapshot)
        try SelfCheckRunner.expectEqual(tightPrepared.mode, .longTool, "缩紧预算的长文仍应走 longTool")
        try SelfCheckRunner.expectEqual(
            tightPrepared.recallBudgetTokens,
            0,
            "尾段优先吃满动态预算时召回预算应为 0"
        )
        let tightText = tightPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(tightText.contains("当前正文尾段"), "尾段优先模型应保留当前正文尾段")
        try SelfCheckRunner.expect(
            tightPrepared.estimatedInputTokens <= 4_000,
            "尾段优先模型仍应遵守输入预算，实际 \(tightPrepared.estimatedInputTokens)"
        )
    }

    private static func checkOmissionMarkers() throws {
        let first = RecalledPassage(
            id: "1-1-2",
            chapterNumber: 1,
            chapterTitle: "分隔",
            startParagraph: 1,
            endParagraph: 2,
            text: "第一段\n\n第二段",
            score: 1,
            estimatedTokens: 20
        )
        let rangedNext = RecalledPassage(
            id: "1-5-6",
            chapterNumber: 1,
            chapterTitle: "分隔",
            startParagraph: 5,
            endParagraph: 6,
            text: "第五段\n\n第六段",
            score: 1,
            estimatedTokens: 20
        )
        let expectedRangeToolMarker = MusePromptBuilder.omissionMarker(
            startParagraph: 3,
            endParagraph: 4,
            enableTools: true
        )
        let expectedRangeFallbackMarker = MusePromptBuilder.omissionMarker(
            startParagraph: 3,
            endParagraph: 4,
            enableTools: false
        )
        let expectedSingleToolMarker = MusePromptBuilder.omissionMarker(
            startParagraph: 3,
            endParagraph: 3,
            enableTools: true
        )
        let expectedSingleFallbackMarker = MusePromptBuilder.omissionMarker(
            startParagraph: 3,
            endParagraph: 3,
            enableTools: false
        )
        try SelfCheckRunner.expect(
            expectedRangeToolMarker.contains("第 3–4 段")
                && expectedRangeToolMarker.contains(MuseRecallTools.readManuscriptName)
                && expectedRangeFallbackMarker.contains("第 3–4 段")
                && !expectedRangeFallbackMarker.contains(MuseRecallTools.readManuscriptName)
                && expectedSingleToolMarker.contains("第 3 段")
                && !expectedSingleToolMarker.contains("–")
                && expectedSingleFallbackMarker.contains("第 3 段")
                && !expectedSingleFallbackMarker.contains(MuseRecallTools.readManuscriptName),
            "省略标记应区分单段与区间，并仅在工具模式下引导 read_manuscript"
        )

        let toolFormatted = MusePromptBuilder.formatRecalledPassages(
            [first, rangedNext],
            enableTools: true
        )
        try SelfCheckRunner.expect(
            toolFormatted.contains(expectedRangeToolMarker),
            "工具模式应插入带 read_manuscript 提示的区间省略标记"
        )
        let fallbackFormatted = MusePromptBuilder.formatRecalledPassages(
            [first, rangedNext],
            enableTools: false
        )
        try SelfCheckRunner.expect(
            fallbackFormatted.contains(expectedRangeFallbackMarker),
            "保底模式应插入无工具引导的区间省略标记"
        )

        let adjacentNext = RecalledPassage(
            id: "1-4-5",
            chapterNumber: 1,
            chapterTitle: "分隔",
            startParagraph: 4,
            endParagraph: 5,
            text: "第四段\n\n第五段",
            score: 1,
            estimatedTokens: 20
        )
        try SelfCheckRunner.expect(
            MusePromptBuilder.formatRecalledPassages([first, adjacentNext], enableTools: true)
                .contains(expectedSingleToolMarker),
            "工具模式单段省略应使用单段标记"
        )
        try SelfCheckRunner.expect(
            MusePromptBuilder.formatRecalledPassages([first, adjacentNext], enableTools: false)
                .contains(expectedSingleFallbackMarker),
            "保底模式单段省略应使用单段标记"
        )

        let otherChapter = RecalledPassage(
            id: "2-8-9",
            chapterNumber: 2,
            chapterTitle: "后章",
            startParagraph: 8,
            endParagraph: 9,
            text: "第八段\n\n第九段",
            score: 1,
            estimatedTokens: 20
        )
        let crossChapterFormatted = MusePromptBuilder.formatRecalledPassages(
            [first, otherChapter],
            enableTools: true
        )
        try SelfCheckRunner.expect(
            !crossChapterFormatted.contains("此处省略"),
            "跨章衔接不应插入同章省略标记"
        )

        let manuscript = makeOmissionMarkerManuscript()
        var toolSettings = AppSettings()
        toolSettings.enableRecallTools = true
        var fallbackSettings = toolSettings
        fallbackSettings.enableRecallTools = false
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写“铜钥匙”的场景"),
            manuscript: manuscript,
            messages: [],
            settings: toolSettings,
            projectID: "p-omission-tool",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 300,
            continuationAnchor: nil,
            inputBudget: 16_000,
            streamingEnabled: true
        )
        let toolPrepared = MusePromptBuilder.prepare(snapshot)
        try SelfCheckRunner.expectEqual(toolPrepared.mode, .longTool, "省略标记工具场景应走 longTool")
        let toolText = toolPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(
            toolText.contains(expectedRangeToolMarker),
            "longTool 实际装配应在同章不连续召回块之间插入省略标记"
        )
        try SelfCheckRunner.expect(
            !toolPrepared.deliveredParagraphNumbers.contains(3)
                && !toolPrepared.deliveredParagraphNumbers.contains(4),
            "省略段号不应计入 deliveredParagraphNumbers，实际 \(toolPrepared.deliveredParagraphNumbers.sorted())"
        )

        var fallbackSnapshot = snapshot
        fallbackSnapshot.settings = fallbackSettings
        fallbackSnapshot.projectID = "p-omission-fallback"
        let fallbackPrepared = MusePromptBuilder.prepare(fallbackSnapshot)
        try SelfCheckRunner.expectEqual(fallbackPrepared.mode, .longFallback, "省略标记保底场景应走 longFallback")
        let fallbackText = fallbackPrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(
            fallbackText.contains(expectedRangeFallbackMarker),
            "longFallback 实际装配应在同章不连续召回块之间插入省略标记"
        )
        try SelfCheckRunner.expect(
            !fallbackText.contains(MuseRecallTools.readManuscriptName),
            "longFallback 省略标记不应引导调用不可用工具"
        )
        try SelfCheckRunner.expect(
            !fallbackPrepared.deliveredParagraphNumbers.contains(3)
                && !fallbackPrepared.deliveredParagraphNumbers.contains(4),
            "保底省略段号不应计入 deliveredParagraphNumbers，实际 \(fallbackPrepared.deliveredParagraphNumbers.sorted())"
        )
    }

    private static func checkStrictBodyRange() throws {
        var settings = AppSettings()
        settings.enableRecallTools = true
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: makeLongManuscript(),
            messages: [],
            settings: settings,
            projectID: "p-strict-body-range",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 200_000,
            streamingEnabled: true
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        try SelfCheckRunner.expectEqual(
            prepared.mode,
            .longTool,
            "高预算下正文超过所选末尾字数时仍应走长文工具模式"
        )
        try SelfCheckRunner.expectEqual(prepared.tools.count, 3, "长文工具模式应携带 3 个工具")
        let text = prepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(!text.contains("第1段："), "未选全文时不得自动塞入前部正文")
        try SelfCheckRunner.expect(text.contains("第45段："), "未选全文时应保留所选尾段")

        var wholeSnapshot = snapshot
        wholeSnapshot.bodyPromptSendWhole = true
        let wholePrepared = MusePromptBuilder.prepare(wholeSnapshot)
        try SelfCheckRunner.expectEqual(
            wholePrepared.mode,
            .wholeManuscript,
            "显式选择发全文时应走全量模式"
        )
        try SelfCheckRunner.expect(
            wholePrepared.messages.map(\.content).joined(separator: "\n").contains("第1段："),
            "显式全量模式应包含正文开头"
        )
    }

    private static func checkHistoryAndMessageModes() throws {
        var settings = AppSettings()
        settings.globalPreset = ""
        settings.aiFlavorRules = ""
        settings.skills = []
        settings.enableRecallTools = false
        var messages: [ChatMessage] = []
        for index in 0..<24 {
            let long = String(repeating: "旧对话内容第\(index)轮。", count: 20)
            messages.append(ChatMessage(role: .user, content: long))
            messages.append(ChatMessage(role: .assistant, content: long))
        }
        let lastUser = ChatMessage(role: .user, content: "最近一轮用户指令")
        let lastAssistant = ChatMessage(role: .assistant, content: "最近一轮助手回复")
        messages.append(lastUser)
        messages.append(lastAssistant)

        let historyBudget = 12_000
        let rawHistoryTokens = TokenEstimator.estimate(
            messages: PromptComposer.llmMessages(from: messages, reasoningPolicy: settings.reasoningContextPolicy)
        )
        try SelfCheckRunner.expect(
            rawHistoryTokens + 4_000 > historyBudget,
            "历史样本加上尾段应明显超出输入预算，不依赖默认提示词长度"
        )

        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "基于最近对话继续"),
            manuscript: makeLongManuscript(),
            messages: messages,
            settings: settings,
            projectID: "p-history",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: historyBudget
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        try SelfCheckRunner.expect(prepared.omittedHistoryMessages > 0, "超预算历史应从旧到新裁剪")
        let historyText = prepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(historyText.contains("最近一轮用户指令"), "应保留最近用户消息")
        try SelfCheckRunner.expect(historyText.contains("最近一轮助手回复"), "应保留最近助手回复")
        try SelfCheckRunner.expect(prepared.estimatedInputTokens <= historyBudget, "裁剪后历史应落在输入预算内")

        let summaryMessage = ChatMessage(
            role: .user,
            content: "原始长内容不应发送",
            contextMode: .summaryOnly,
            prunedSummary: "这是前情摘要"
        )
        let excludedMessage = ChatMessage(
            role: .assistant,
            content: "排除内容不应发送",
            contextMode: .excluded
        )
        let modeSnapshot = MusePromptSnapshot(
            action: .send(instruction: "继续"),
            manuscript: shortManuscript,
            messages: [summaryMessage, excludedMessage],
            settings: settings,
            projectID: "p-mode",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 16_000
        )
        let modePrepared = MusePromptBuilder.prepare(modeSnapshot)
        let modeText = modePrepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(modeText.contains("[前情摘要：这是前情摘要]"), "summaryOnly 消息应替换为中性摘要")
        try SelfCheckRunner.expect(!modeText.contains("原始长内容不应发送"), "summaryOnly 不应发送原文")
        try SelfCheckRunner.expect(!modeText.contains("排除内容不应发送"), "excluded 消息不应发送")

        let reasoningMessage = ChatMessage(role: .assistant, content: "回答")
        let withReasoning = PromptComposer.llmMessages(
            from: [reasoningMessage],
            reasoningPolicy: .none
        )
        try SelfCheckRunner.expect(withReasoning.first?.reasoningContent == nil, "reasoningPolicy.none 不应回灌历史思维链")
    }

    private static func checkHistoryReFoldBoundary() throws {
        let body = String(repeating: "旧对话内容。", count: 20)
        var messages: [ChatMessage] = []
        for index in 0..<16 {
            messages.append(ChatMessage(role: .user, content: "第\(index)轮用户：" + body))
            messages.append(ChatMessage(role: .assistant, content: "第\(index)轮助手：" + body))
        }
        var settings = AppSettings()
        settings.globalPreset = ""
        settings.aiFlavorRules = ""
        settings.skills = []
        settings.enableRecallTools = false
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: makeLongManuscript(),
            messages: messages,
            settings: settings,
            projectID: "p-refold-history",
            bodyPromptSendWhole: false,
            bodyPromptTailCodePoints: 4_000,
            continuationAnchor: nil,
            inputBudget: 8_000
        )
        let prepared = MusePromptBuilder.prepare(snapshot)
        guard let boundary = prepared.updatedReFoldBoundary else {
            throw SelfCheckRunner.Failure(message: "提示词装配应回传更新后的 ReFold 边界")
        }
        let historyText = prepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(boundary.boundaryTurnIndex > 0, "超预算历史应推进 ReFold 边界")
        try SelfCheckRunner.expectEqual(boundary.boundaryTurnIndex % boundary.stride, 0, "ReFold 边界应落在固定步长上")
        try SelfCheckRunner.expectEqual(prepared.omittedHistoryMessages, boundary.boundaryTurnIndex, "折叠消息数应与边界推进量一致")
        try SelfCheckRunner.expect(historyText.contains("已滑出窗口步骤 #0-"), "折叠后应注入紧凑区间提示")
        try SelfCheckRunner.expect(historyText.contains("第15轮助手："), "折叠后应保留最近历史原文")
        try SelfCheckRunner.expect(!historyText.contains("第0轮用户："), "已折叠的早期对话不应继续整段发送")

        var nextSnapshot = snapshot
        nextSnapshot.reFoldBoundary = boundary
        nextSnapshot.messages.append(ChatMessage(role: .user, content: "补一句"))
        nextSnapshot.messages.append(ChatMessage(role: .assistant, content: "收到"))
        let nextPrepared = MusePromptBuilder.prepare(nextSnapshot)
        try SelfCheckRunner.expectEqual(
            nextPrepared.updatedReFoldBoundary?.boundaryTurnIndex,
            boundary.boundaryTurnIndex,
            "持久化边界在追加少量对话后不应继续前移"
        )
    }

    private static func checkRewritePrompt() throws {
        let manuscript = "前文衔接内容。待改写的原句。后文衔接内容。"
        let ns = manuscript as NSString
        let range = ns.range(of: "待改写的原句")
        var settings = AppSettings()
        settings.globalPreset = "REWRITE-PRESET"
        settings.aiFlavorRules = "REWRITE-FLAVOR"
        settings.skills = [Skill(name: "REWRITE-SKILL", content: "SKILL-CONTENT", enabled: true)]
        let messages = MusePromptBuilder.buildRewritePrompt(
            manuscript: manuscript,
            range: range,
            selection: "待改写的原句",
            instruction: "更克制",
            settings: settings
        )
        try SelfCheckRunner.expectEqual(messages.count, 2, "选区改写应输出 system + user 两条消息")
        let system = messages.first?.content ?? ""
        let user = messages.last?.content ?? ""
        try SelfCheckRunner.expect(system.contains("REWRITE-PRESET") && system.contains("REWRITE-FLAVOR"), "改写应带全局预设与去 AI 味规范")
        try SelfCheckRunner.expect(system.contains("REWRITE-SKILL"), "改写应带技能")
        try SelfCheckRunner.expect(user.contains("前文衔接内容") && user.contains("后文衔接内容"), "改写应保留前后文衔接")
        try SelfCheckRunner.expect(user.contains("待改写的原句") && user.contains("更克制"), "改写应包含选中片段与要求")
    }

    private static func checkRetryAfterTrimming() throws {
        let manuscript = "第一章 长章\n" + String(repeating: "风从山谷穿过，灯影摇动旧窗。", count: 700)
        let snapshot = MusePromptSnapshot(
            action: .send(instruction: "继续写"),
            manuscript: manuscript,
            messages: [],
            settings: AppSettings(),
            projectID: "p-retry",
            bodyPromptSendWhole: true,
            bodyPromptTailCodePoints: 5_000,
            continuationAnchor: nil,
            inputBudget: 6_000
        )
        let result = try MusePromptBuilder.retryAfterTrimming(snapshot)
        guard case .prepared(let prepared) = result else {
            throw SelfCheckRunner.Failure(message: "全量超预算时应能通过裁剪正文末尾重试成功，实际 \(result)")
        }
        try SelfCheckRunner.expect(prepared.estimatedInputTokens <= 6_000, "裁剪重试后应回到输入预算内")
        let text = prepared.messages.map(\.content).joined(separator: "\n")
        try SelfCheckRunner.expect(text.contains("风从山谷穿过"), "裁剪重试应保留正文末尾内容")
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
#endif
