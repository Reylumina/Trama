#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeLedgersAndMemoryChecks() {
        // 验证增量脏写不会重写未修改的兄弟实体密文，以及线性剧情时间线布局。
        check("narrative.incrementalStoreAndRailLayout") {
            try SelfCheckRunner.withTempDirectory("inc-store") { root in
                let files = FileStore(root: root)
                let pid = "inc-book"

                let entityA = EntityPage(id: "e_a", kind: .character, name: "林昭", summary: "初版")
                let entityB = EntityPage(id: "e_b", kind: .location, name: "旧书店", summary: "初版")
                let t0 = Date(timeIntervalSince1970: 1_795_700_000)

                var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
                try graph.appendNode(
                    PlotNode(
                        id: "main_1",
                        parentID: "root",
                        summary: "采纳正文：雨夜推门",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 10, quote: "雨夜推门"),
                        createdAt: t0.addingTimeInterval(10)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "main_2",
                        parentID: "main_1",
                        summary: "采纳正文：钟楼会面",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 12, utf16Length: 8, quote: "钟楼会面"),
                        createdAt: t0.addingTimeInterval(25)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "merge_1",
                        parentID: "main_2",
                        summary: "两线汇合",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 20, utf16Length: 10, quote: "两线汇合"),
                        createdAt: t0.addingTimeInterval(30)
                    )
                )

                let ws1 = NarrativeState(storyGraph: graph, entityPages: ["e_a": entityA, "e_b": entityB])
                try files.narrative.saveWorkspace(ws1, previous: nil, projectID: pid)

                let bURL = files.narrative.entityFileURL(entityID: "e_b", projectID: pid)
                let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
                try FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: bURL.path)

                var ws2 = ws1
                ws2.entityPages["e_a"]?.summary = "更新摘要"
                try files.narrative.saveWorkspace(ws2, previous: ws1, projectID: pid)

                let bAttrs = try FileManager.default.attributesOfItem(atPath: bURL.path)
                let bMTime = bAttrs[.modificationDate] as? Date
                try expect(
                    bMTime == pastDate,
                    "未变更的兄弟实体文件不应被增量写盘重新覆盖"
                )

                let activeLayout = PlotTimelineLayout.build(graph: graph)
                let visibleIDs = Set(activeLayout.rows.map(\.id))
                let main1Row = activeLayout.rows.first { $0.id == "main_1" }
                let mergeRow = activeLayout.rows.first { $0.id == "merge_1" }
                try expect(
                    visibleIDs.contains("main_1")
                        && visibleIDs.contains("main_2")
                        && visibleIDs.contains("merge_1")
                        && visibleIDs.contains("root")
                        && activeLayout.totalNodeCount == 4
                        && activeLayout.rows.first?.id == "merge_1"
                        && main1Row?.isHead == false
                        && mergeRow?.isHead == true
                        && mergeRow?.parentSummary == "采纳正文：钟楼会面",
                    "线性时间线布局应按时间倒序展开当前路径并保留承接摘要"
                )
                return "增量脏写保护 + 线性时间线布局 ok"
            }
        }

        // 验证回退历史后 ReFold 存根清理及叙事状态超预算重试裁剪至预算内。
        check("narrative.budgetTrimmingAndStubCleanup") {
            let t0 = Date(timeIntervalSince1970: 1_795_800_000)
            let graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
            var workspace = NarrativeState(storyGraph: graph)
            try workspace.synchronizeMaterializedHead()

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id

            // 验证对话缩短后 ReFold 清理过期存根键。
            let staleBoundary = ReFoldBoundary(
                boundaryTurnIndex: 6,
                stride: 3,
                foldedStepNotes: [0: "旧零", 5: "过期五"],
                deduplicatedStubs: [1: "step:0", 7: "step:2"]
            )
            let shrunk = ReFoldManager.apply(
                history: [.user("新首轮"), .assistant("新首答")],
                boundary: staleBoundary,
                effectiveInputBudget: 16_000
            )
            try expect(
                shrunk.updatedBoundary.foldedStepNotes.isEmpty
                    && shrunk.updatedBoundary.deduplicatedStubs.isEmpty,
                "对话回退缩短后必须清理失效的 ReFold 存根记录"
            )

            // 验证开启叙事状态且超预算时 retryAfterTrimming 可准确裁至预算内并回传 ReFold 边界。
            let longBody = String(repeating: "城楼夜雪落满石阶与铁甲。", count: 500)
            let tightSnapshot = WriterPromptSnapshot(
                action: .send(instruction: "继续写城楼"),
                manuscript: longBody,
                messages: [],
                settings: settings,
                projectID: "trim-book",
                enabledUniverseEntryIDs: [],
                bodyPromptSendWhole: true,
                bodyPromptTailCodePoints: 12_000,
                continuationAnchor: nil,
                explicitBodyRange: .full,
                inputBudget: 1_800,
                narrativeState: workspace,
                enableReadOnlyTools: false
            )
            let trimResult = try WriterPromptBuilder.retryAfterTrimming(tightSnapshot)
            var trimmedAccepted = false
            if case .prepared(let trimmedPrepared) = trimResult {
                trimmedAccepted = trimmedPrepared.estimatedInputTokens <= 1_800
                    && trimmedPrepared.updatedReFoldBoundary != nil
            }
            try expect(trimmedAccepted, "叙事状态超预算时 retryAfterTrimming 应成功收敛至预算以内")
            return "存根清理 + 超预算收敛 ok"
        }

        // 验证单源实时账本直写、纯剧情因果脉络检索与 ledgers.json 持久化/缺失回填。
        check("narrative.liveLedgersAndCausalAncestors") {
            try SelfCheckRunner.withTempDirectory("live-ledger") { root in
                let files = FileStore(root: root)
                let pid = "live-ledger-book"
                let t0 = Date(timeIntervalSince1970: 1_795_900_000)

                var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
                try graph.appendNode(
                    PlotNode(
                        id: "beat_a",
                        parentID: "root",
                        summary: "码头接头",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "老码头停着无灯乌篷"),
                        delta: PlotNodeDelta(
                            entityPageUpserts: [
                                EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "码头来客")
                            ],
                            factEvents: [
                                WorldFactEvent(
                                    entityID: "e_lin",
                                    attribute: FactAttribute.Key.possession,
                                    value: "青铜短匙",
                                    nodeID: "beat_a",
                                    quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "怀里揣着青铜短匙"),
                                    createdAt: t0.addingTimeInterval(5)
                                )
                            ]
                        ),
                        createdAt: t0.addingTimeInterval(10)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "beat_b",
                        parentID: "beat_a",
                        summary: "密室破译",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 10, utf16Length: 8, quote: "暗格夹层铜钥匙"),
                        createdAt: t0.addingTimeInterval(20)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "beat_c",
                        parentID: "beat_b",
                        summary: "雨夜对峙",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 20, utf16Length: 10, quote: "两人同时掏出铜钥匙"),
                        createdAt: t0.addingTimeInterval(30)
                    )
                )

                let ancestors = graph.causalAncestorSummaries(of: "beat_c", limit: 8)
                let ancestorJoined = ancestors.joined(separator: "\n")
                let impactedIDs = Set(graph.descendants(of: "beat_b").map(\.id))
                try expect(
                    ancestorJoined.contains("码头接头")
                        && ancestorJoined.contains("密室破译")
                        && impactedIDs.contains("beat_c"),
                    "线性时间线应提取全部祖先脉络并准确找出下游受影响节拍"
                )

                let linPage = EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "码头来客")
                var workspace = NarrativeState(storyGraph: graph, entityPages: ["e_lin": linPage])
                let nodeCountBefore = workspace.storyGraph.nodes.count

                let liveDelta = PlotNodeDelta(
                    factEvents: [
                        WorldFactEvent(
                            entityID: "e_lin",
                            attribute: FactAttribute.Key.location,
                            value: "钟楼顶层",
                            nodeID: "direct",
                            quoteAnchor: TextSpanAnchor.make(utf16Start: 24, utf16Length: 6, quote: "登上钟楼顶层"),
                            createdAt: t0.addingTimeInterval(40)
                        )
                    ],
                    threadEvents: [
                        ProspectiveThreadEvent(
                            threadID: "th_bell",
                            kind: .plant,
                            goal: "铜钟裂痕",
                            activationCue: "敲响午夜钟声",
                            relatedEntityIDs: ["e_lin"],
                            intendedHorizonNodeOffset: 4,
                            evidenceAnchor: TextSpanAnchor.make(utf16Start: 28, utf16Length: 6, quote: "钟面生出细纹"),
                            nodeID: "direct",
                            createdAt: t0.addingTimeInterval(40)
                        )
                    ]
                )
                let liveState = workspace.applyLedgerDelta(liveDelta)
                try expect(
                    workspace.hasLiveLedgers
                        && workspace.storyGraph.nodes.count == nodeCountBefore
                        && liveState.activeFacts.values.contains { $0.value == "钟楼顶层" }
                        && liveState.threads["th_bell"]?.goal == "铜钟裂痕",
                    "单源实时账本应支持 O(1) 原位更新且不向剧情图谱追加管理节点"
                )

                try files.narrative.saveWorkspace(workspace, previous: nil, projectID: pid)
                let ledgersURL = files.narrative.narrativeDirectory(pid).appendingPathComponent("ledgers.json")
                try expect(
                    FileManager.default.fileExists(atPath: ledgersURL.path),
                    "保存叙事状态时必须写出加密的 ledgers.json 实时账本文件"
                )

                guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: pid) else {
                    throw StoreStateError.notLoaded
                }
                try expect(
                    reloaded.hasLiveLedgers
                        && reloaded.threads["th_bell"]?.goal == "铜钟裂痕"
                        && reloaded.activeFacts.values.contains { $0.value == "钟楼顶层" },
                    "从磁盘加载工作区应完整恢复实时账本"
                )

                try FileManager.default.removeItem(at: ledgersURL)
                guard case .loaded(let backfilled) = files.narrative.loadWorkspaceState(projectID: pid) else {
                    throw StoreStateError.notLoaded
                }
                try expect(
                    backfilled.hasLiveLedgers
                        && backfilled.activeFacts.values.contains { $0.value == "青铜短匙" },
                    "当 ledgers.json 缺失时加载路径应自动从图谱基线回填实时账本"
                )
                return "实时账本 + 纯因果图谱 + ledgers 缺失回填 ok"
            }
        }

        // 验证多厂商（Anthropic / Gemini）工具调用与结果序列化。
        check("narrative.providerToolCallSerialization") {
            let toolCall = LLMToolCall(
                id: "tc_1",
                functionName: NarrativeReadTools.grepManuscriptName,
                arguments: #"{"pattern":"铜钟"}"#
            )
            let toolReq = LLMRequest(
                model: "claude-sonnet-4-5",
                messages: [
                    .system("系统提示"),
                    .user("检索铜钟线索"),
                    .assistantToolCalls([toolCall], content: ""),
                    .toolResult(callID: "tc_1", content: "第 2 页：铜钟裂痕贯顶。"),
                ],
                tools: NarrativeReadTools.definitions
            )

            let anthropicData = AnthropicClient.requestBody(
                for: toolReq,
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .high)
            )
            let anthropicJSON = (try? JSONSerialization.jsonObject(with: anthropicData)) as? [String: Any]
            let anthropicMessages = (anthropicJSON?["messages"] as? [[String: Any]]) ?? []
            let anthropicTools = (anthropicJSON?["tools"] as? [[String: Any]]) ?? []
            let hasAnthropicToolUse = anthropicMessages.contains { msg in
                let blocks = (msg["content"] as? [[String: Any]]) ?? []
                return blocks.contains { ($0["type"] as? String) == "tool_use" && ($0["id"] as? String) == "tc_1" }
            }
            let hasAnthropicToolResult = anthropicMessages.contains { msg in
                let blocks = (msg["content"] as? [[String: Any]]) ?? []
                return blocks.contains {
                    ($0["type"] as? String) == "tool_result" && ($0["tool_use_id"] as? String) == "tc_1"
                }
            }
            try expect(
                hasAnthropicToolUse && hasAnthropicToolResult && !anthropicTools.isEmpty,
                "Anthropic 请求体必须准确序列化 tool_use 与 tool_result 轮次"
            )

            let geminiData = GeminiClient.requestBody(
                for: toolReq,
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .high)
            )
            let geminiJSON = (try? JSONSerialization.jsonObject(with: geminiData)) as? [String: Any]
            let geminiContents = (geminiJSON?["contents"] as? [[String: Any]]) ?? []
            let geminiTools = (geminiJSON?["tools"] as? [[String: Any]]) ?? []
            let hasGeminiCall = geminiContents.contains { item in
                let parts = (item["parts"] as? [[String: Any]]) ?? []
                return parts.contains { part in
                    let call = part["functionCall"] as? [String: Any]
                    return (call?["name"] as? String) == NarrativeReadTools.grepManuscriptName
                }
            }
            let hasGeminiResponse = geminiContents.contains { item in
                let parts = (item["parts"] as? [[String: Any]]) ?? []
                return parts.contains { part in
                    let resp = part["functionResponse"] as? [String: Any]
                    return (resp?["name"] as? String) == NarrativeReadTools.grepManuscriptName
                }
            }
            try expect(
                hasGeminiCall && hasGeminiResponse && !geminiTools.isEmpty,
                "Gemini 请求体必须准确序列化 functionCall 与 functionResponse 轮次"
            )
            return "Anthropic/Gemini 工具序列化 ok"
        }

        // 验证无工具模式下缓存 BM25 回退召回、待写规划节拍注入与仿写模板写入。
        check("narrative.fallbackBM25AndPlannedBeatInjection") {
            try SelfCheckRunner.withTempDirectory("bm25-planned") { root in
                let files = FileStore(root: root)
                let t0 = Date(timeIntervalSince1970: 1_795_900_000)

                var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
                try graph.appendNode(
                    PlotNode(
                        id: "beat_a",
                        parentID: "root",
                        summary: "码头接头",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "老码头停着无灯乌篷"),
                        createdAt: t0.addingTimeInterval(10)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "beat_b",
                        parentID: "beat_a",
                        summary: "密室破译",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 10, utf16Length: 8, quote: "暗格夹层铜钥匙"),
                        createdAt: t0.addingTimeInterval(20)
                    )
                )
                try graph.appendNode(
                    PlotNode(
                        id: "beat_c",
                        parentID: "beat_b",
                        summary: "雨夜对峙",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 20, utf16Length: 10, quote: "两人同时掏出铜钥匙"),
                        createdAt: t0.addingTimeInterval(30)
                    )
                )
                var workspace = NarrativeState(storyGraph: graph)

                let page0 = "老码头青石阶下压着半截铜钥匙，林昭曾在此低声立誓。"
                let page1 = String(repeating: "风吹长街灯影微明。", count: 30) + "\n夜雨未歇，林昭独自望向街角。"
                let fullManuscript = page0 + "\n\n" + page1
                var bm25 = ManuscriptIndex.IncrementalBM25Index()
                _ = bm25.updatePage(index: 0, text: page0, utf16Start: 0)
                _ = bm25.updatePage(index: 1, text: page1, utf16Start: (page0 as NSString).length + 2)

                var settings = AppSettings()
                settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
                settings.activeProviderID = settings.providers[0].id

                let composed = ContextOrchestrator.compose(
                    workspace: workspace,
                    manuscript: fullManuscript,
                    history: [],
                    userInstruction: "查明铜钥匙下落",
                    settings: settings,
                    enabledUniverseEntryIDs: [],
                    tailCodePointLimitOverride: 20,
                    inputBudget: 16_000,
                    enableTools: false,
                    bm25Index: bm25
                )
                let mergedPrompt = composed.messages.map(\.content).joined(separator: "\n")
                try expect(
                    composed.usedFallbackBM25
                        && mergedPrompt.contains("老码头青石阶下压着半截铜钥匙")
                        && mergedPrompt.contains("码头接头")
                        && mergedPrompt.contains("密室破译"),
                    "关闭原生工具时编排器应使用缓存增量 BM25 召回早期正文，并将多亲本因果脉络注入工作区"
                )

                try expect(
                    workspace.storyGraph.plannedBeatSummary() == nil,
                    "已关联正文的节点不应误判为待写规划节拍"
                )
                try workspace.storyGraph.appendNode(
                    PlotNode(
                        id: "plan_d",
                        parentID: "beat_c",
                        summary: "码头当面拆穿假信",
                        createdAt: t0.addingTimeInterval(45)
                    )
                )
                try expect(
                    workspace.storyGraph.plannedBeatSummary() == "码头当面拆穿假信",
                    "未绑定正文的当前规划节拍应被准确提取"
                )
                let plannedPrompt = ContextOrchestrator.compose(
                    workspace: workspace,
                    manuscript: fullManuscript,
                    history: [],
                    userInstruction: "继续写",
                    settings: settings,
                    enabledUniverseEntryIDs: [],
                    inputBudget: 16_000,
                    enableTools: false,
                    bm25Index: bm25
                )
                let plannedText = plannedPrompt.messages.map(\.content).joined(separator: "\n")
                try expect(
                    plannedText.contains("【本幕待写目标】") && plannedText.contains("码头当面拆穿假信"),
                    "当前待写规划节拍必须直接注入提示词工作区，不得被祖先过滤误伤"
                )

                let syncSession = ProjectSession(
                    project: Project(id: "sync-book", title: "测试书"),
                    payload: ProjectPayload(),
                    store: files,
                    readOnly: true
                )
                _ = syncSession.narrative.ensureState()
                syncSession.narrative.updateStyleTemplate("短句白描，重动作少形容。")
                try expect(
                    syncSession.narrative.styleTemplate == "短句白描，重动作少形容。",
                    "仿写模板变更应写入叙事状态"
                )
                return "BM25 回退 + 规划目标注入 + 仿写模板联动 ok"
            }
        }

        // 验证撤回对话关联剧情节拍级联修剪/撤销恢复、四类设定抽取合并及级联删除。
        check("narrative.entityExtractionAndRollback") {
            try SelfCheckRunner.withTempDirectory("entity-rollback") { root in
                let files = FileStore(root: root)
                let session = ProjectSession(
                    project: Project(id: "rollback-book", title: "回退与设定测试"),
                    payload: ProjectPayload(),
                    store: files,
                    readOnly: true
                )
                var ws = session.narrative.ensureState()
                let t0 = Date(timeIntervalSince1970: 1_796_000_000)

                try ws.storyGraph.appendNode(
                    PlotNode(
                        id: "c1",
                        parentID: "root",
                        summary: "第一幕",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 4, quote: "雨落石阶"),
                        sourceMessageID: "msg_ai_1",
                        delta: PlotNodeDelta(
                            entityPageUpserts: [
                                EntityPage(id: "char_lin", kind: .character, name: "林昭")
                            ],
                            factEvents: [
                                WorldFactEvent(
                                    entityID: "char_lin",
                                    attribute: FactAttribute.Key.location,
                                    value: "青石巷",
                                    nodeID: "c1"
                                )
                            ]
                        ),
                        createdAt: t0.addingTimeInterval(10)
                    )
                )
                try ws.storyGraph.appendNode(
                    PlotNode(
                        id: "c2",
                        parentID: "c1",
                        summary: "第二幕",
                        manuscriptAnchor: TextSpanAnchor.make(utf16Start: 4, utf16Length: 4, quote: "推门入室"),
                        sourceMessageID: "msg_ai_2",
                        delta: PlotNodeDelta(
                            factEvents: [
                                WorldFactEvent(
                                    entityID: "char_lin",
                                    attribute: FactAttribute.Key.location,
                                    value: "暗室",
                                    nodeID: "c2"
                                )
                            ],
                            epistemicBeliefs: [
                                EpistemicBelief(
                                    characterID: "char_lin",
                                    topic: "暗格",
                                    believedTruth: "已打开",
                                    knowsSecret: true,
                                    updatedAtNodeID: "c2"
                                )
                            ]
                        ),
                        createdAt: t0.addingTimeInterval(20)
                    )
                )
                try ws.synchronizeMaterializedHead()
                session.narrative.noteUpdated(ws)

                guard let savedSnapshot = session.narrative.pruneStoryNodes(forMessageIDs: ["msg_ai_1"]) else {
                    try expect(false, "撤回绑定节拍的消息时必须剪除对应节拍及其下游子节拍")
                    return ""
                }
                try expect(
                    session.narrative.state?.storyGraph.nodes["c1"] == nil
                        && session.narrative.state?.storyGraph.nodes["c2"] == nil
                        && session.narrative.state?.storyGraph.headNodeID == "root"
                        && session.narrative.state?.activeFacts.isEmpty == true
                        && session.narrative.state?.epistemicBeliefs.isEmpty == true,
                    "撤回早期消息应级联修剪其引出的剧情子树并将头节点与支线账本同步退回根节拍"
                )

                session.narrative.restoreStoryRollback(savedSnapshot)
                let restoredState = session.narrative.state?.currentState()
                try expect(
                    session.narrative.state?.storyGraph.nodes["c1"] != nil
                        && session.narrative.state?.storyGraph.nodes["c2"] != nil
                        && session.narrative.state?.storyGraph.headNodeID == "c2"
                        && restoredState?.facts(for: "char_lin").first?.value == "暗室"
                        && restoredState?.beliefs(for: "char_lin").first?.believedTruth == "已打开",
                    "撤销撤回提示条后应完整恢复先前修剪的剧情线及对应的支线事实与认知"
                )

                try session.narrative.addPlotBeat(summary: "夜探：地窖试探")
                _ = session.narrative.pruneStoryNodes(
                    forMessageIDs: ["msg_u_3"],
                    removedUserContents: ["夜探：地窖试探（触发伏笔）"]
                )
                try expect(
                    session.narrative.state?.storyGraph.headNodeID == "c2"
                        && !(session.narrative.state?.storyGraph.nodes.values.contains {
                            $0.summary == "夜探：地窖试探"
                        } ?? false),
                    "撤回携带规划节拍指令的用户消息时应同步清理未动笔的同名规划节拍"
                )

                let existingChar = EntityPage(
                    id: "char_lin",
                    kind: .character,
                    name: "林昭",
                    aliases: ["阿昭"],
                    summary: "初入码头",
                    currentFactIDs: ["fact_1"],
                    conflictWarnings: ["待核对旧伤"],
                    enabled: true,
                    updatedAt: t0
                )
                let extractRaw = """
                {"entities":[
                  {"id":"char_lin","kind":"character","name":"林昭","aliases":["林捕快"],"identity":"巡夜捕快","summary":"发现暗格铜匙","voice_profile":"言简意赅","hard_boundaries":["绝不留活口"]},
                  {"id":"","kind":"location","name":"旧书店","aliases":["沈记书铺"],"identity":"接头据点","summary":"地窖通往河道"},
                  {"id":"","kind":"artifact","name":"青铜短匙","aliases":[],"identity":"库房钥匙","summary":"齿痕缺角"},
                  {"id":"","kind":"lore","name":"宵禁律","aliases":[],"identity":"城防制度","summary":"亥时后禁行主街"}
                ]}
                """
                let parsed = try EntityExtractor.parseEntities(
                    from: extractRaw,
                    existingPages: [existingChar],
                    now: t0.addingTimeInterval(30)
                )
                let byKind = Dictionary(grouping: parsed.upserts, by: \.kind)
                let mergedLin = parsed.upserts.first { $0.id == "char_lin" }
                try expect(
                    parsed.added == 3
                        && parsed.updated == 1
                        && byKind[.character]?.count == 1
                        && byKind[.location]?.count == 1
                        && byKind[.artifact]?.count == 1
                        && byKind[.lore]?.count == 1
                        && mergedLin?.summary.contains("发现暗格铜匙") == true
                        && mergedLin?.aliases.contains("阿昭") == true
                        && mergedLin?.aliases.contains("林捕快") == true
                        && mergedLin?.conflictWarnings == ["待核对旧伤"]
                        && mergedLin?.currentFactIDs == ["fact_1"],
                    "设定提取器应覆盖四类设定并在更新已有设定时保留原告警、原别名与事实索引"
                )

                var delWorkspace = NarrativeState(storyGraph: StoryGraph.makeInitial(now: t0))
                delWorkspace.applyLedgerDelta(
                    PlotNodeDelta(
                        entityPageUpserts: [existingChar],
                        factEvents: [
                            WorldFactEvent(entityID: "char_lin", attribute: "所在地", value: "旧书店", nodeID: "root")
                        ],
                        epistemicBeliefs: [
                            EpistemicBelief(characterID: "char_lin", topic: "密室", believedTruth: "未知", knowsSecret: false, updatedAtNodeID: "root")
                        ]
                    )
                )
                let deleted = delWorkspace.deleteEntityPage(id: "char_lin")
                try expect(
                    deleted
                        && delWorkspace.entityPages["char_lin"] == nil
                        && delWorkspace.activeFacts.isEmpty
                        && delWorkspace.epistemicBeliefs.isEmpty,
                    "删除设定档案时应同步级联清除绑定到该设定的已知事实与角色认知"
                )

                return "撤回修剪恢复 + 四类设定提取合并 + 级联删除 ok"
            }
        }

        // 验证账本重对齐、删除不复活、动态卷纲稳定冻结前缀与 POV 私有认知隔离。
        check("narrative.ledgerRealignAndPOVPrefixStability") {
            let t0 = Date(timeIntervalSince1970: 1_795_900_000)
            let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", aliases: ["阿昭"])
            let shen = EntityPage(id: "c_shen", kind: .character, name: "沈砚")
            let rootInit = PlotNode(
                id: "root",
                summary: "开篇",
                delta: PlotNodeDelta(
                    entityPageUpserts: [lin, shen]
                ),
                createdAt: t0
            )
            var graph = StoryGraph(rootNodeID: "root", headNodeID: "root", nodes: ["root": rootInit])
            try graph.appendNode(
                PlotNode(
                    id: "main_1",
                    parentID: "root",
                    summary: "林昭独探码头",
                    delta: PlotNodeDelta(
                        factEvents: [
                            WorldFactEvent(entityID: "c_lin", attribute: "location", value: "老码头", nodeID: "main_1", authority: .canonProseQuote)
                        ],
                        epistemicBeliefs: [
                            EpistemicBelief(characterID: "c_lin", topic: "暗门", believedTruth: "通向江边", knowsSecret: true, authority: .canonProseQuote, updatedAtNodeID: "main_1"),
                            EpistemicBelief(characterID: "c_shen", topic: "内鬼", believedTruth: "赵二才是叛徒", knowsSecret: true, authority: .canonProseQuote, updatedAtNodeID: "main_1"),
                        ],
                        threadEvents: [
                            ProspectiveThreadEvent(threadID: "th_a", kind: .plant, goal: "归还铜匙", nodeID: "main_1")
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "branch_b",
                    parentID: "main_1",
                    summary: "改走北门客栈",
                    delta: PlotNodeDelta(
                        factEvents: [
                            WorldFactEvent(entityID: "c_lin", attribute: "location", value: "北门客栈", nodeID: "branch_b", authority: .canonProseQuote)
                        ]
                    ),
                    createdAt: t0.addingTimeInterval(20)
                )
            )

            var ws = NarrativeState(storyGraph: graph)
            try ws.synchronizeMaterializedHead()
            let manualLore = EntityPage(id: "lore_manual", kind: .lore, name: "海禁密令", identity: "子时闭港")
            try ws.amendHeadLedger(PlotNodeDelta(entityPageUpserts: [manualLore]))
            ws.realignLedgersToHead()
            let mainRestored = ws.currentState()
            try expect(
                mainRestored.threads["th_a"] != nil
                    && mainRestored.epistemicBeliefs["c_lin\u{1F}暗门"] != nil
                    && mainRestored.activeFacts["c_lin\u{1F}location"]?.value == "北门客栈"
                    && mainRestored.entityPages["lore_manual"] != nil,
                "amendHeadLedger 后 realignLedgersToHead 应保留修订到头节点的实体档案"
            )

            ws.pyramid = NarrativePyramid(
                volumeOneLiners: ["第一卷：雾港潮声下的暗线初现"],
                closedPlotlines: ["林昭在旧书店识破伪造信函"],
                recentSceneCards: ["雨夜潜行至老码头岸边"]
            )
            let p0 = "林昭记得老码头青石阶下压着半截铜钥匙，雨点打在石缝间发出闷响。"
            let p1 = String(repeating: "夜色沉沉，潮声漫过堤岸。", count: 12) + "林昭与沈砚在廊下对视。"
            let fullText = p0 + "\n\n" + p1
            var bm25 = ManuscriptIndex.IncrementalBM25Index()
            _ = bm25.updatePage(index: 0, text: p0, utf16Start: 0)
            _ = bm25.updatePage(index: 1, text: p1, utf16Start: (p0 as NSString).length + 2)

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id

            let composed = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: fullText,
                history: [],
                userInstruction: "铜钥匙，老码头，留意沈砚神色",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 40,
                inputBudget: 16_000,
                enableTools: true,
                povCharacterID: "c_lin",
                bm25Index: bm25
            )
            let merged = composed.messages.map(\.content).joined(separator: "\n")
            let volumeCount = merged.components(separatedBy: "第一卷：雾港潮声下的暗线初现").count - 1
            try expect(
                !composed.usedFallbackBM25
                    && volumeCount == 1
                    && !composed.frozenSystemPrefix.contains("第一卷：雾港潮声下的暗线初现")
                    && !composed.frozenSystemPrefix.contains("bookIndexLines")
                    && merged.contains("第一卷：雾港潮声下的暗线初现")
                    && merged.contains("林昭在旧书店识破伪造信函")
                    && merged.contains("高关联早期细节预检")
                    && merged.contains("老码头青石阶下压着半截铜钥匙")
                    && !merged.contains("赵二才是叛徒"),
                "开启工具时应把易变卷纲置于动态槽位以维持冻结前缀稳定性，并保持 POV 私有认知隔离"
            )

            var deleteBranchWS = ws
            _ = deleteBranchWS.deleteEntityPage(id: "c_lin")
            deleteBranchWS.realignLedgersToHead()
            let afterDelete = deleteBranchWS.currentState()
            try expect(
                afterDelete.entityPages["c_lin"] == nil
                    && afterDelete.facts(for: "c_lin").isEmpty,
                "全局删除实体档案后账本重对齐不得复活该实体及其残留事实"
            )
            return "账本重对齐 + 删除防复活 + 冻结前缀与 POV 隔离 ok"
        }

        // 验证一跳离场实体扩展、BM25 近因决胜与增量解析新实体去重发现。
        check("narrative.oneHopRecallAndBM25RecencyTiebreak") {
            let t0 = Date(timeIntervalSince1970: 1_795_900_000)
            let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", aliases: ["阿昭"])
            let rootInit = PlotNode(
                id: "root",
                summary: "开篇",
                delta: PlotNodeDelta(entityPageUpserts: [lin]),
                createdAt: t0
            )
            var oneHopWS = NarrativeState(storyGraph: StoryGraph(rootNodeID: "root", headNodeID: "root", nodes: ["root": rootInit]))
            try oneHopWS.synchronizeMaterializedHead()
            let zhaoOffStage = EntityPage(id: "c_zhao", kind: .character, name: "赵二", identity: "漕帮暗桩")
            oneHopWS.applyLedgerDelta(
                PlotNodeDelta(
                    entityPageUpserts: [zhaoOffStage],
                    factEvents: [
                        WorldFactEvent(
                            entityID: "c_lin",
                            attribute: FactAttribute.Key.relation,
                            value: "暗中追查赵二行踪",
                            nodeID: "root",
                            authority: .canonProseQuote
                        )
                    ]
                ),
                sourceNodeID: "root"
            )
            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id
            let oneHopPrompt = ContextOrchestrator.compose(
                workspace: oneHopWS,
                manuscript: "林昭独自站在老码头石阶前。",
                history: [],
                userInstruction: "林昭查看码头潮水",
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 40,
                inputBudget: 16_000,
                enableTools: false
            )
            let oneHopJoined = oneHopPrompt.messages.map(\.content).joined(separator: "\n")
            try expect(
                oneHopPrompt.onStageEntityIDs.contains("c_lin")
                    && !oneHopPrompt.onStageEntityIDs.contains("c_zhao")
                    && oneHopJoined.contains("【关联离场实体（一跳）】")
                    && oneHopJoined.contains("赵二")
                    && oneHopJoined.contains("漕帮暗桩"),
                "纯符号一跳关系扩展应将在场实体关系指向的离场启用实体轻量带入上下文"
            )

            var recencyBM25 = ManuscriptIndex.IncrementalBM25Index()
            let rP0 = "青铜短匙静静躺在潮湿石缝里。"
            let rP1 = String(repeating: "风吹过长廊暮色渐沉。", count: 3)
            let rP2 = "青铜短匙静静躺在潮湿石缝里。"
            _ = recencyBM25.updatePage(index: 0, text: rP0, utf16Start: 0)
            _ = recencyBM25.updatePage(index: 1, text: rP1, utf16Start: (rP0 as NSString).length + 2)
            _ = recencyBM25.updatePage(
                index: 2,
                text: rP2,
                utf16Start: (rP0 as NSString).length + (rP1 as NSString).length + 4
            )
            let recencyHits = recencyBM25.recall(
                queryTerms: ["青铜短匙"],
                instructionText: "石缝",
                excludeTrailingUTF16: 0,
                maxResults: 1,
                maxTokens: 500
            )
            try expect(
                recencyHits.first?.index == 2 && recencyHits.first?.text == rP2,
                "BM25 词法得分相近时应借助极轻加法近因决胜优先召回更近段落"
            )

            let excerpt = "沈清秋推开松鹤楼的后门，低声提起那只南诏秘匣。"
            let discoveryJSON = """
            {"new_entities":[
              {"name":"林昭","kind":"character","identity":"重复实体"},
              {"name":"松鹤楼","kind":"location","identity":"南城茶楼","quote":"松鹤楼的后门"},
              {"name":"南诏秘匣","kind":"artifact","identity":"紫檀木盒","aliases":["秘匣"]},
              {"name":"莫须有刺客","kind":"character","identity":"原文不存在"}
            ],"facts":[]}
            """
            let discovered = try DeltaExtractor.parseDelta(
                from: discoveryJSON,
                excerpt: excerpt,
                nodeID: "main_1",
                knownEntities: [lin]
            )
            try expect(
                discovered.delta.entityPageUpserts.count == 2
                    && Set(discovered.delta.entityPageUpserts.map(\.name)) == ["松鹤楼", "南诏秘匣"],
                "增量解析应自动发现原文中出现的新实体，过滤已知实体与无原文依据的幻觉实体"
            )
            return "一跳召回 + BM25 近因决胜 + 新实体自动发现 ok"
        }

        // 验证金字塔阶段/卷纲滚动汇总与待补抽队列、POV 视角 manifest 加密往返持久化。
        check("narrative.pyramidRollupAndManifestPersistence") {
            var pyramid = NarrativePyramid(
                recentSceneCards: ["幕1", "幕2", "幕3", "幕4", "幕5", "幕6"]
            )
            try expect(PyramidConsolidator.needsSceneRollup(in: pyramid), "6 张场拍卡应触发阶段滚动汇总")
            let cards = PyramidConsolidator.pendingSceneCardsForRollup(in: pyramid)
            let sceneSummary = PyramidConsolidator.deterministicFallbackSummary(cards, maxChars: 120)
            PyramidConsolidator.applySceneRollup(summary: sceneSummary, consumedCount: cards.count, to: &pyramid)
            try expect(
                pyramid.recentSceneCards == ["幕5", "幕6"] && pyramid.closedPlotlines.count == 1,
                "阶段滚动汇总后应保留最近 2 张场拍卡并压入 closedPlotlines"
            )

            pyramid.closedPlotlines = (1...10).map { "阶段\($0)" }
            try expect(PyramidConsolidator.needsVolumeRollup(in: pyramid), "10 条阶段摘要应触发卷纲滚动汇总")
            let plots = PyramidConsolidator.pendingPlotlinesForRollup(in: pyramid)
            let volSummary = PyramidConsolidator.deterministicFallbackSummary(plots, maxChars: 150)
            PyramidConsolidator.applyVolumeRollup(summary: volSummary, consumedCount: plots.count, to: &pyramid)
            try expect(
                pyramid.closedPlotlines == ["阶段9", "阶段10"] && pyramid.volumeOneLiners.count == 1,
                "卷纲滚动汇总后应保留最近 2 条阶段摘要并压入 volumeOneLiners"
            )

            return try SelfCheckRunner.withTempDirectory("mem-upgrade") { tempRoot in
                let files = FileStore(root: tempRoot)
                var ws = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "root"))
                ws.pyramid = pyramid
                ws.pendingSyncNodeIDs = ["main_1", "main_2"]
                ws.activePOVCharacterID = "c_lin"
                try files.narrative.saveWorkspace(ws, projectID: "mem_p1")
                if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "mem_p1") {
                    try expect(
                        reloaded.pendingSyncNodeIDs == ["main_1", "main_2"]
                            && reloaded.activePOVCharacterID == "c_lin",
                        "待补抽节点队列与激活 POV 视角必须经 manifest 加密往返持久化"
                    )
                } else {
                    throw StoreStateError.notLoaded
                }

                return "金字塔滚动 + POV/脏队列 manifest 持久化 ok"
            }
        }

        // 激活 POV 无盲区时仍注入限知约束且不破 Tier 0；头节点修订支持线性重放
        check("narrative.povDirectiveAndHeadLedgerAmendments") {
            let t0 = Date(timeIntervalSince1970: 1_796_200_000)
            var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
            let lin = EntityPage(
                id: "c_lin",
                kind: .character,
                name: "林昭",
                summary: "谨慎克制",
                identity: "守码头人",
                updatedAt: t0
            )
            try graph.appendNode(
                PlotNode(
                    id: "commit_1",
                    parentID: "root",
                    summary: "采纳正文：雨夜登船",
                    manuscriptAnchor: TextSpanAnchor.make(
                        pageIndex: 0,
                        utf16Start: 0,
                        utf16Length: 10,
                        quote: "雨夜登船。",
                        paragraphText: "雨夜登船。"
                    ),
                    delta: PlotNodeDelta(entityPageUpserts: [lin]),
                    createdAt: t0.addingTimeInterval(10)
                )
            )
            try graph.appendNode(
                PlotNode(
                    id: "plan_1",
                    parentID: "commit_1",
                    summary: "码头当面拆穿假信",
                    createdAt: t0.addingTimeInterval(20)
                )
            )

            var ws = NarrativeState(storyGraph: graph)
            try ws.synchronizeMaterializedHead()
            ws.activePOVCharacterID = "c_lin"

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id

            let omniPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: "雨夜登船。",
                history: [],
                userInstruction: "继续写",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false,
                povCharacterID: nil
            )
            let povPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: "雨夜登船。",
                history: [],
                userInstruction: "继续写",
                settings: settings,
                enabledUniverseEntryIDs: [],
                inputBudget: 16_000,
                enableTools: false,
                povCharacterID: "c_lin"
            )
            let povText = povPrompt.messages.map(\.content).joined(separator: "\n")
            let rewriteMessages = ContextOrchestrator.buildRewritePrompt(
                workspace: ws,
                manuscript: "雨夜登船。",
                range: NSRange(location: 0, length: 5),
                selection: "雨夜登船。",
                instruction: "润色",
                settings: settings
            )
            let rewriteText = rewriteMessages.map(\.content).joined(separator: "\n")
            try expect(
                omniPrompt.frozenSystemPrefix == povPrompt.frozenSystemPrefix
                    && povText.contains("【当前叙事视角（POV：林昭）】")
                    && povText.contains("林昭（当前视角）")
                    && rewriteText.contains("【当前叙事视角（POV：林昭）】"),
                "激活叙事视角应在无盲区时也向续写与改写注入显式限知约束，且不破坏 Tier 0 静态前缀缓存"
            )

            let nodeCountBeforeAmend = ws.storyGraph.nodes.count
            let headBeforeAmend = ws.storyGraph.headNodeID
            let amendedThread = ProspectiveThreadEvent(
                threadID: "th_amend",
                kind: .plant,
                goal: "查清假信笔迹来源",
                activationCue: "假信",
                authority: .authorDirective,
                nodeID: headBeforeAmend,
                createdAt: t0.addingTimeInterval(40)
            )
            _ = try ws.amendHeadLedger(
                PlotNodeDelta(threadEvents: [amendedThread]),
                timestamp: t0.addingTimeInterval(40)
            )
            try expect(
                ws.storyGraph.nodes.count == nodeCountBeforeAmend
                    && ws.storyGraph.headNodeID == headBeforeAmend
                    && ws.storyGraph.plannedBeatSummary() == "码头当面拆穿假信"
                    && ws.currentState().threads["th_amend"]?.goal == "查清假信笔迹来源",
                "头节点账本修订应原地落盘而不新增剧情节点，且不遮蔽待写规划节拍"
            )
            ws.realignLedgersToHead()
            try expect(
                ws.currentState().threads["th_amend"]?.goal == "查清假信笔迹来源",
                "头节点修订补丁必须随账本重放完整保留"
            )

            return "叙事视角显式约束 + 头节点账本修订 ok"
        }

    }
}
#endif
