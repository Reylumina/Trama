#if DEBUG
import Foundation

extension SelfCheck {

    @MainActor
    static func runContextEngineChecks() {
        // 统一叙事编排、语域门控、因果截断与架构回归断言
        check("writer.orchestratorAndRegressions") {
            var ws = NarrativeState()
            ws.applyLedgerDelta(
                PlotNodeDelta(
                    entityPageUpserts: [
                        EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                        EntityPage(id: "c_off", kind: .character, name: "远方配角", identity: "闲人"),
                    ],
                    factEvents: [
                        WorldFactEvent(
                            id: "f_loc",
                            entityID: "c_lin",
                            attribute: "location",
                            value: "客栈二楼",
                            nodeID: ws.storyGraph.headNodeID,
                            authority: .canonProseQuote
                        ),
                    ],
                    threadEvents: [
                        ProspectiveThreadEvent(
                            threadID: "th_seal",
                            kind: .plant,
                            goal: "半枚印章",
                            activationCue: "揭开印章所属势力",
                            nodeID: ws.storyGraph.headNodeID
                        ),
                    ]
                ),
                sourceNodeID: ws.storyGraph.headNodeID
            )
            let settings = AppSettings()
            let prepared = WriterPromptBuilder.prepare(
                WriterPromptSnapshot(
                    action: .send(instruction: "林昭推开窗观察街面"),
                    manuscript: "夜色已深，林昭坐在客栈里。",
                    messages: [],
                    settings: settings,
                    projectID: "book-state",
                    enabledUniverseEntryIDs: [],
                    bodyPromptSendWhole: false,
                    bodyPromptTailCodePoints: 1_000,
                    continuationAnchor: nil,
                    explicitBodyRange: .full,
                    inputBudget: 16_000,
                    narrativeState: ws
                )
            )
            let systemText = prepared.messages.first(where: { $0.role == "system" })?.content ?? ""
            let lastUser = prepared.messages.last?.content ?? ""
            try expect(
                !systemText.contains("半枚印章") && !systemText.contains("客栈二楼"),
                "动态场景工作记忆不应写入 system 前缀破坏缓存"
            )
            try expect(
                lastUser.contains("林昭推开窗观察街面") && lastUser.contains("客栈二楼"),
                "尾部工作区应包含用户指令与在场状态"
            )

            // 回归 1：AnchorExtractor.appendPage 同页分块不得抹除前块锚点
            var anchorIdx = AnchorIndex()
            let entities = [EntityPage(id: "c_lin", kind: .character, name: "林昭")]
            AnchorExtractor.appendPage("林昭推开了第一扇木门。", pageIndex: 0, baseUTF16Offset: 0, knownEntities: entities, to: &anchorIdx)
            AnchorExtractor.appendPage("林昭走上第二层石阶。", pageIndex: 0, baseUTF16Offset: 3_500, knownEntities: entities, to: &anchorIdx)
            let hasFirstChunk = anchorIdx.anchors.contains { $0.span.utf16Start < 100 }
            let hasSecondChunk = anchorIdx.anchors.contains { $0.span.utf16Start >= 3_500 }
            try expect(
                hasFirstChunk && hasSecondChunk,
                "同页多块 AnchorExtractor.appendPage 必须同时保留前块与后块锚点"
            )

            // 回归 2：ReFoldManager 不得重复计算已折叠前缀导致每轮前移边界
            var longHistory: [LLMMessage] = []
            for i in 0..<12 {
                longHistory.append(.user("第\(i)轮：" + String(repeating: "内容", count: 80)))
                longHistory.append(.assistant("回复\(i)：" + String(repeating: "正文", count: 80)))
            }
            let firstFold = ReFoldManager.apply(
                history: longHistory,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 4),
                modelContextWindow: 32_000,
                effectiveInputBudget: 2_000,
                allowRestoreTool: false
            )
            let secondFold = ReFoldManager.apply(
                history: longHistory,
                boundary: firstFold.updatedBoundary,
                modelContextWindow: 32_000,
                effectiveInputBudget: 2_000,
                allowRestoreTool: false
            )
            try expect(
                secondFold.updatedBoundary.boundaryTurnIndex == firstFold.updatedBoundary.boundaryTurnIndex,
                "ReFold 折叠后在相同历史上再次调用不得继续前移 boundaryTurnIndex"
            )

            // 场景动态匹配文风参考（MUSE 语域对齐与宁缺毋滥门控）
            let combatSample = PromptAssembly.Corpus(
                libraryID: "lib",
                libraryName: "节选",
                entryID: "s_combat",
                entryName: "[场景:动作｜节奏:快｜对白:低] 短句动作交锋与节奏压迫",
                category: "仿写样本",
                text: "刀光一闪。他侧身避开，反手扣住对方手腕。"
            )
            let dialogueSample = PromptAssembly.Corpus(
                libraryID: "lib",
                libraryName: "节选",
                entryID: "s_dlg",
                entryName: "[场景:对白｜节奏:中｜对白:高] 人物对白试探与言外之意留白",
                category: "仿写样本",
                text: "“茶凉了。”他没有抬头。“凉了正好醒神。”"
            )
            let routed = StyleDistiller.styleReferenceBlock(
                from: [combatSample, dialogueSample],
                maxSamples: 1,
                instructionText: "写一段两人喝茶试探的克制对白",
                queryText: "茶盏轻响。"
            )
            try expect(
                routed.injectedEntryIDs == ["s_dlg"] && routed.block != nil,
                "文风参考应按结构化语域标签优先匹配契合当前场景的样本"
            )
            let mismatchFiltered = StyleDistiller.styleReferenceBlock(
                from: [dialogueSample],
                maxSamples: 1,
                instructionText: "写一段大雨荒原环境描写",
                queryText: "暴雨倾盆而下，他独自穿过荒原石阶，风声灌满长廊，远山灯火熄灭。"
            )
            try expect(
                mismatchFiltered.injectedEntryIDs.isEmpty && mismatchFiltered.block == nil,
                "描写/叙述场景遇到对白语域样本时应严格按语域门控返回 nil（宁缺毋滥）"
            )

            // 因果截断（Causal Cutoff）：锚点之后的未来文本不得被 BM25 召回
            let pastChapter = "第一章：林昭在雾港城捡到一枚玄铁令牌。\n"
                + String(repeating: "街巷行人匆匆而过。\n", count: 25)
            let midCurrent = "第五章：林昭正准备前往客栈。"
            let futureSpoiler = "\n第十章未来剧透：其实玄铁令牌是南疆王族信物。"
            let fullBook = pastChapter + midCurrent + futureSpoiler
            let causalEnd = (pastChapter + midCurrent as NSString).length
            let recalledPast = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: fullBook,
                activeWindowText: midCurrent,
                queryTerms: ["林昭", "玄铁令牌", "南疆王族"],
                instructionText: "玄铁令牌是什么",
                causalLimit: causalEnd
            ).map(\.text).joined(separator: "\n")
            try expect(
                recalledPast.contains("雾港城") && !recalledPast.contains("南疆王族信物"),
                "BM25 检索必须遵守因果截断，不得泄漏锚点之后的未来剧情"
            )
            return "统一叙事编排 / Anchor 分块保留 / ReFold 缓存稳定 / 因果截断 ok"
        }

        // 端侧 BM25 仅检索未被末尾窗口覆盖的早期历史片段
        check("store.manuscriptBM25Recall") {
            let early = "第一章：林昭在雾港城老码头买下一艘黑木船，船舱暗格里藏着一张泛黄海图。\n"
            let filler = String(repeating: "夜风吹过长街，众人各自沉默赶路。\n", count: 30)
            let recent = "第十章：林昭站在客栈二楼，望着远处海面。"
            let full = early + filler + recent
            let recalled = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: full,
                activeWindowText: recent,
                queryTerms: ["林昭", "海图"],
                instructionText: "林昭取出早年买船时藏起来的东西"
            )
            try expect(!recalled.isEmpty, "应召回早期黑木船与海图设定")
            let combined = recalled.map(\.text).joined(separator: "\n")
            try expect(combined.contains("泛黄海图"), "召回内容应包含早期硬事实")
            try expect(!combined.contains("站在客栈二楼"), "不应重复召回当前末尾窗口已有的片段")
            return "BM25 早期历史召回 \(recalled.count) 段 ok"
        }

        // 预设生效链路：冲突消解、尾部锚定与 out-of-band 分流
        check("context.presetPipeline") {
            var settings = AppSettings()
            settings.globalPreset = "全局预设：保持冷峻现实主义。"
            settings.skills = Skill.defaults
            settings.corpusEnabled = false

            let frozen = ContextOrchestrator.buildFrozenSystemPrefix(
                globalPreset: settings.globalPreset,
                aiFlavorRules: "",
                skills: settings.skills,
                universes: [],
                preservedStyle: StyleDistillation()
            )
            let customSkill = Skill(
                id: "custom_skill",
                name: "自定义技能",
                content: "不输出没有帮助的固定流程或工作清单"
            )
            let customFrozen = ContextOrchestrator.buildFrozenSystemPrefix(
                globalPreset: settings.globalPreset,
                aiFlavorRules: "",
                skills: [customSkill],
                universes: [],
                preservedStyle: StyleDistillation()
            )
            try expect(
                !frozen.contains("不输出没有帮助的固定流程或工作清单")
                    && frozen.contains("若全局预设规定了格式或流程，以全局预设为准")
                    && customFrozen.contains("不输出没有帮助的固定流程或工作清单"),
                "全局预设应消解内置技能冲突，并逐字保留其他技能"
            )

            let workspace = NarrativeState()
            var tailSettings = AppSettings()
            tailSettings.globalPreset = "保持冷峻。"
            tailSettings.reinforceStyleAtTail = true
            let expectedAnchor = "【本轮执行预设】\n保持冷峻。"
            let anchored = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "夜雨敲窗，林昭坐在灯下。",
                history: [],
                userInstruction: "继续写他起身。",
                settings: tailSettings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false
            )
            let anchoredTail = anchored.messages
                .filter { $0.role != "system" }
                .map(\.content)
                .joined(separator: "\n")
            try expect(
                anchoredTail.contains(expectedAnchor)
                    && anchored.ephemeralTailInstruction == nil
                    && anchored.didInjectTailPresetAnchor,
                "reinforceStyleAtTail 开启且非 out-of-band 时应逐字锚定尾部预设并保持 ephemeralTailInstruction 为 nil"
            )

            tailSettings.reinforceStyleAtTail = false
            let unanchored = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "夜雨敲窗，林昭坐在灯下。",
                history: [],
                userInstruction: "继续写他起身。",
                settings: tailSettings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false
            )
            let unanchoredTail = unanchored.messages
                .filter { $0.role != "system" }
                .map(\.content)
                .joined(separator: "\n")
            let tooLong = String(repeating: "长", count: ContextOrchestrator.maxTailPresetReinforcementChars + 1)
            try expect(
                !unanchoredTail.contains("【本轮执行预设】")
                    && unanchored.ephemeralTailInstruction == nil
                    && !unanchored.didInjectTailPresetAnchor
                    && ContextOrchestrator.buildTailPresetReinforcement(
                        globalPreset: tooLong
                    ).isEmpty,
                "关闭尾锚或预设超过 1500 字时应跳过尾部锚定，不做截断或摘要"
            )

            tailSettings.reinforceStyleAtTail = true
            let outOfBand = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "夜雨敲窗，林昭坐在灯下。",
                history: [],
                userInstruction: "继续写他起身。",
                settings: tailSettings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false,
                useOutOfBandTailInstruction: true
            )
            let outOfBandTail = outOfBand.messages
                .filter { $0.role != "system" }
                .map(\.content)
                .joined(separator: "\n")
            try expect(
                !outOfBandTail.contains("【本轮执行预设】")
                    && outOfBand.ephemeralTailInstruction == expectedAnchor
                    && outOfBand.didInjectTailPresetAnchor,
                "out-of-band 模式不得在 Tier 2 重复发送尾部预设，只写入 ephemeralTailInstruction"
            )

            var rewriteSettings = AppSettings()
            rewriteSettings.globalPreset = "REWRITE_GLOBAL_PRESET"
            rewriteSettings.skills = Skill.defaults + [
                Skill(id: "disabled_skill", name: "禁用技能", content: "DISABLED_SKILL", enabled: false),
            ]
            let source = "前文林昭推门。林昭停步回头。后文夜雨未歇。"
            let target = "林昭停步回头。"
            let rewriteMessages = ContextOrchestrator.buildRewritePrompt(
                workspace: nil,
                manuscript: source,
                range: (source as NSString).range(of: target),
                selection: target,
                instruction: "改得更克制",
                settings: rewriteSettings
            )
            let rewriteSystem = rewriteMessages.first(where: { $0.role == "system" })?.content ?? ""
            try expect(
                rewriteSystem.contains("REWRITE_GLOBAL_PRESET")
                    && rewriteSystem.contains("若全局预设规定了格式或流程，以全局预设为准")
                    && !rewriteSystem.contains("DISABLED_SKILL"),
                "改写提示词应注入全局预设与启用技能，并排除禁用技能"
            )
            return "预设冲突消解 + Tier 2 锚定 + out-of-band + 改写预设 ok"
        }

        // 质心样本必须经过与其他范例相同的语域与抑对话门控
        check("context.centroidDialogueGate") {
            let dialogueCentroid = CorpusEntry(
                id: "centroid_dialogue",
                source: "样本",
                title: "高对白质心",
                text: "“你来了？”他问。“嗯。”她答。“坐吧。”",
                category: "仿写样本"
            )
            let workspace = NarrativeState(
                preservedStyle: StyleDistillation(
                    centroidExemplar: dialogueCentroid,
                    exemplars: []
                )
            )
            var settings = AppSettings()
            settings.corpusEnabled = true
            settings.globalPreset = ""
            let suppressed = ContextOrchestrator.compose(
                workspace: workspace,
                manuscript: "雨夜长街无人，林昭独行。",
                history: [],
                userInstruction: "以叙述为主，减少对话，描写雨夜荒原。",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false
            )
            let suppressedTail = suppressed.messages
                .filter { $0.role != "system" }
                .map(\.content)
                .joined(separator: "\n")
            try expect(
                !suppressedTail.contains("“你来了？”"),
                "质心样本不得绕过抑对话与语域门控注入动态尾部"
            )
            return "质心语域门控 ok"
        }

        // ReFold 禁用恢复工具时不得留下指向已折叠步骤的悬空工具存根
        check("narrative.reFoldNoDanglingToolStub") {
            let duplicateOutput = "第 12 页：" + String(repeating: "旧码头账册记录盐引去向。", count: 14)
            let history: [LLMMessage] = [
                .user("第零轮：" + String(repeating: "旧日船契。", count: 60)),
                .assistant("第一轮：" + String(repeating: "码头往事。", count: 60)),
                .toolResult(callID: "tc_old", content: duplicateOutput),
                .user("第二轮：" + String(repeating: "核对账册。", count: 8)),
                .assistant("第二轮回复：" + String(repeating: "查验细节。", count: 8)),
                .toolResult(callID: "tc_new", content: duplicateOutput),
                .user("最近第一轮。"),
                .assistant("最近回复一。"),
                .user("最近第二轮。"),
                .assistant("最近回复二。"),
                .user("最近第三轮。"),
                .assistant("最近回复三。"),
            ]
            let plan = ReFoldManager.apply(
                history: history,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: 3),
                modelContextWindow: 32_000,
                effectiveInputBudget: 1_024,
                allowRestoreTool: false
            )
            let joined = plan.messages.map(\.content).joined(separator: "\n")
            try expect(
                plan.updatedBoundary.boundaryTurnIndex >= 3
                    && plan.deduplicatedToolCount == 0
                    && plan.updatedBoundary.deduplicatedStubs.isEmpty
                    && !joined.contains("重复工具结果")
                    && !joined.contains("step:2")
                    && joined.contains("旧码头账册记录盐引去向"),
                "禁用恢复工具时，跨折叠边界的重复工具输出不得生成指向已折叠步骤的存根"
            )
            return "ReFold 非恢复模式无悬空工具存根 ok"
        }

        // ReFold 统一 64K 窗口、小预算截顶、65% 滞回稳定期与完整 user 轮次对齐
        check("narrative.reFoldHorizonHysteresisAndTurnAlignment") {
            let horizon = ReFoldManager.adaptiveHorizonTokens(
                modelContextWindow: 1_000_000,
                effectiveInputBudget: 100_000
            )
            let lowWater = ReFoldManager.lowWaterTokens(for: horizon)
            try expect(
                ReFoldManager.maxHistoryHorizonTokens == 64_000
                    && horizon == 64_000
                    && ReFoldManager.adaptiveHorizonTokens(
                        modelContextWindow: 128_000,
                        effectiveInputBudget: 100_000
                    ) == 64_000
                    && ReFoldManager.adaptiveHorizonTokens(
                        modelContextWindow: 1_000_000,
                        effectiveInputBudget: 24_000
                    ) == 24_000
                    && lowWater == 41_600,
                "ReFold 应统一封顶 64K、按较小有效输入预算截顶，并以 65% 作为折叠低水位"
            )

            var hysteresisHistory: [LLMMessage] = []
            let messageBody = String(repeating: "旧事", count: 500)
            for turn in 0..<30 {
                hysteresisHistory.append(.user("第\(turn)轮：" + messageBody))
                hysteresisHistory.append(.assistant("回复\(turn)：" + messageBody))
            }
            let stride = ReFoldBoundary().stride
            let firstFold = ReFoldManager.apply(
                history: hysteresisHistory,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: stride),
                modelContextWindow: 128_000,
                effectiveInputBudget: 100_000,
                allowRestoreTool: false
            )
            let activeAfterFold = TokenEstimator.estimate(
                messages: Array(
                    hysteresisHistory[firstFold.updatedBoundary.boundaryTurnIndex...]
                )
            )
            var appendedHistory = hysteresisHistory
            appendedHistory.append(.user("后来他只问了一句：茶凉了吗？"))
            appendedHistory.append(.assistant("没有答话，只把茶盏推了回去。"))
            let secondFold = ReFoldManager.apply(
                history: appendedHistory,
                boundary: firstFold.updatedBoundary,
                modelContextWindow: 128_000,
                effectiveInputBudget: 100_000,
                allowRestoreTool: false
            )
            try expect(
                stride == 4
                    && firstFold.foldedTurnCount > 0
                    && firstFold.updatedBoundary.boundaryTurnIndex
                        == firstFold.foldedTurnCount
                    && firstFold.updatedBoundary.boundaryTurnIndex % stride == 0
                    && activeAfterFold <= lowWater
                    && secondFold.updatedBoundary.boundaryTurnIndex
                        == firstFold.updatedBoundary.boundaryTurnIndex
                    && secondFold.foldedTurnCount
                        == firstFold.updatedBoundary.boundaryTurnIndex,
                "ReFold 应以偶数步长折叠到 65% 低水位，追加少量对话不得继续推进 boundaryTurnIndex"
            )

            let alignedHistory: [LLMMessage] = [
                .user("第零轮：" + String(repeating: "雨夜码头旧事。", count: 35)),
                .assistant("第零轮回复：" + String(repeating: "码头风声未歇。", count: 35)),
                .toolResult(
                    callID: "tc_0",
                    content: "工具返回：" + String(repeating: "旧账册记录。", count: 35)
                ),
                .user("第一轮：" + String(repeating: "查验旧船契。", count: 35)),
                .assistant("第一轮回复：" + String(repeating: "核对签押。", count: 35)),
                .toolResult(
                    callID: "tc_1",
                    content: "工具返回：" + String(repeating: "签押无误。", count: 35)
                ),
                .user("最近一轮：继续追问。" + String(repeating: "灯火未熄。", count: 35)),
                .assistant("最近回复：暂不回应。" + String(repeating: "雨声渐急。", count: 35)),
                .user("保留一。"),
                .assistant("保留一回复。"),
                .user("保留二。"),
                .assistant("保留二回复。"),
            ]
            let aligned = ReFoldManager.apply(
                history: alignedHistory,
                boundary: ReFoldBoundary(boundaryTurnIndex: 0, stride: stride),
                modelContextWindow: 128_000,
                effectiveInputBudget: 1_024,
                allowRestoreTool: false
            )
            try expect(
                aligned.updatedBoundary.boundaryTurnIndex == 6
                    && aligned.foldedTurnCount == 6
                    && aligned.messages.count > 1
                    && aligned.messages[1].role == "user"
                    && aligned.messages[1].content.hasPrefix("最近一轮"),
                "ReFold 边界应跳过孤立 assistant/tool，对齐到完整 user 轮次起点"
            )

            try expect(
                TokenEstimator.contextWindow(for: "gpt-6.2-astra") == 1_000_000
                    && TokenEstimator.contextWindow(for: "claude-opus-5.5") == 1_000_000,
                "gpt-6.2-astra 与 claude-opus-5.5 应识别为 1M 上下文窗"
            )
            return "ReFold 64K 封顶 / 65% 滞回 / user 轮次对齐 / 1M 窗口 ok"
        }

    }
}
#endif
