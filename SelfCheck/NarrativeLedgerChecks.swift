#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    static func narrativeLedgerAndMemoryCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证增量脏写不会重写未修改的兄弟实体密文。
            .concurrent("narrative.incrementalStore") {
                try SelfCheckRunner.withTempDirectory("inc-store") { root in
                    let files = FileStore(root: root)
                    let pid = "inc-book"

                    let entityA = EntityPage(id: "e_a", kind: .character, name: "林昭", summary: "初版")
                    let entityB = EntityPage(id: "e_b", kind: .location, name: "旧书店", summary: "初版")
                    let graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇")

                    let ws1 = NarrativeState(storyGraph: graph, entityPages: ["e_a": entityA, "e_b": entityB])
                    try files.narrative.saveWorkspace(ws1, previous: nil, projectID: pid)

                    let bURL = files.narrative.entityFileURL(entityID: "e_b", projectID: pid)
                    let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
                    try FileManager.default.setAttributes([.modificationDate: pastDate], ofItemAtPath: bURL.path)

                    var ws2 = ws1
                    ws2.entityPages["e_a"]?.summary = "更新摘要"
                    try files.narrative.saveWorkspace(ws2, previous: ws1, projectID: pid)

                    let bAttrs = try FileManager.default.attributesOfItem(atPath: bURL.path)
                    try SelfCheckRunner.expectEqual(
                        bAttrs[.modificationDate] as? Date,
                        pastDate,
                        "未变更的兄弟实体文件不应被增量写盘重新覆盖"
                    )
                    return "增量脏写保护 ok"
                }
            },

            // 验证宿主层线性剧情时间线布局。
            .concurrent("narrative.plotTimelineLayout") {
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

                let activeLayout = PlotTimelineLayout.build(graph: graph)
                let visibleIDs = Set(activeLayout.rows.map(\.id))
                let main1Row = activeLayout.rows.first { $0.id == "main_1" }
                let mergeRow = activeLayout.rows.first { $0.id == "merge_1" }
                try SelfCheckRunner.expect(
                    visibleIDs.isSuperset(of: ["main_1", "main_2", "merge_1", "root"]),
                    "时间线应包含当前路径全部节点"
                )
                try SelfCheckRunner.expectEqual(activeLayout.totalNodeCount, 4, "时间线节点总数不对")
                try SelfCheckRunner.expectEqual(activeLayout.rows.first?.id, "merge_1", "线性时间线应按时间倒序排列")
                try SelfCheckRunner.expectEqual(main1Row?.isHead, false, "非末尾节点不应标为 head")
                try SelfCheckRunner.expectEqual(mergeRow?.isHead, true, "末尾节点应标为 head")
                try SelfCheckRunner.expectEqual(mergeRow?.parentSummary, "采纳正文：钟楼会面", "应保留承接摘要")
                return "线性时间线布局 ok"
            },

            // 验证单源实时账本直写与 ledgers.json 加密持久化/缺失自动回填。
            .concurrent("narrative.liveLedgersPersistenceAndBackfill") {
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
                    try SelfCheckRunner.expect(workspace.hasLiveLedgers, "应用实时账本增量后 hasLiveLedgers 应为 true")
                    try SelfCheckRunner.expectEqual(workspace.storyGraph.nodes.count, nodeCountBefore, "直写实时账本不应追加剧情节点")
                    try SelfCheckRunner.expect(liveState.activeFacts.values.contains { $0.value == "钟楼顶层" }, "实时账本应记录新事实")
                    try SelfCheckRunner.expectEqual(liveState.threads["th_bell"]?.goal, "铜钟裂痕", "实时账本应记录新伏笔")

                    try files.narrative.saveWorkspace(workspace, previous: nil, projectID: pid)
                    let ledgersURL = files.narrative.narrativeDirectory(pid).appendingPathComponent("ledgers.json")
                    try SelfCheckRunner.expect(
                        FileManager.default.fileExists(atPath: ledgersURL.path),
                        "保存叙事状态时必须写出加密的 ledgers.json 实时账本文件"
                    )

                    guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: pid) else {
                        throw SelfCheckRunner.Failure(message: "从磁盘加载工作区应成功")
                    }
                    try SelfCheckRunner.expect(reloaded.hasLiveLedgers, "重载后应保留实时账本标记")
                    try SelfCheckRunner.expectEqual(reloaded.threads["th_bell"]?.goal, "铜钟裂痕", "重载后应恢复伏笔")
                    try SelfCheckRunner.expect(reloaded.activeFacts.values.contains { $0.value == "钟楼顶层" }, "重载后应恢复事实")

                    try FileManager.default.removeItem(at: ledgersURL)
                    guard case .loaded(let backfilled) = files.narrative.loadWorkspaceState(projectID: pid) else {
                        throw SelfCheckRunner.Failure(message: "ledgers.json 缺失时应自动回填并加载成功")
                    }
                    try SelfCheckRunner.expect(backfilled.hasLiveLedgers, "缺失回填后 hasLiveLedgers 应为 true")
                    try SelfCheckRunner.expect(backfilled.activeFacts.values.contains { $0.value == "青铜短匙" }, "缺失回填应从图谱基线恢复事实")
                    return "实时账本持久化 + ledgers 缺失回填 ok"
                }
            },

            // 验证仿写模板变更写入宿主叙事状态。
            .mainActor("narrative.styleTemplateSync") {
                try SelfCheckRunner.withTempDirectory("style-sync") { root in
                    let files = FileStore(root: root)
                    let syncSession = ProjectSession(
                        project: Project(id: "sync-book", title: "测试书"),
                        payload: ProjectPayload(),
                        store: files,
                        readOnly: true
                    )
                    _ = syncSession.narrative.ensureState()
                    syncSession.narrative.updateStyleTemplate("短句白描，重动作少形容。")
                    try SelfCheckRunner.expectEqual(
                        syncSession.narrative.styleTemplate,
                        "短句白描，重动作少形容。",
                        "仿写模板变更应写入叙事状态"
                    )
                    return "仿写模板联动 ok"
                }
            },

            // 验证撤回对话关联剧情节拍的级联修剪、撤销恢复与未动笔规划节拍清理。
            .mainActor("narrative.storyNodeRollbackAndRestore") {
                try SelfCheckRunner.withTempDirectory("entity-rollback") { root in
                    let files = FileStore(root: root)
                    let session = ProjectSession(
                        project: Project(id: "rollback-book", title: "回退测试"),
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
                                entityPageUpserts: [EntityPage(id: "char_lin", kind: .character, name: "林昭")],
                                factEvents: [WorldFactEvent(entityID: "char_lin", attribute: FactAttribute.Key.location, value: "青石巷", nodeID: "c1")]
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
                                factEvents: [WorldFactEvent(entityID: "char_lin", attribute: FactAttribute.Key.location, value: "暗室", nodeID: "c2")],
                                epistemicBeliefs: [EpistemicBelief(characterID: "char_lin", topic: "暗格", believedTruth: "已打开", knowsSecret: true, updatedAtNodeID: "c2")]
                            ),
                            createdAt: t0.addingTimeInterval(20)
                        )
                    )
                    try ws.synchronizeMaterializedHead()
                    session.narrative.noteUpdated(ws)

                    let savedSnapshot = try SelfCheckRunner.expectUnwrap(
                        session.narrative.pruneStoryNodes(forMessageIDs: ["msg_ai_1"]),
                        "撤回绑定节拍的消息时必须剪除对应节拍及其下游子节拍"
                    )
                    try SelfCheckRunner.expect(session.narrative.state?.storyGraph.nodes["c1"] == nil, "c1 应被剪除")
                    try SelfCheckRunner.expect(session.narrative.state?.storyGraph.nodes["c2"] == nil, "下游 c2 应级联剪除")
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.headNodeID, "root", "头节点应退回 root")
                    try SelfCheckRunner.expect(session.narrative.state?.activeFacts.isEmpty == true, "账本事实应清空")
                    try SelfCheckRunner.expect(session.narrative.state?.epistemicBeliefs.isEmpty == true, "角色认知应清空")

                    session.narrative.restoreStoryRollback(savedSnapshot)
                    let restoredState = session.narrative.state?.currentState()
                    try SelfCheckRunner.expect(session.narrative.state?.storyGraph.nodes["c1"] != nil, "恢复后 c1 应存在")
                    try SelfCheckRunner.expect(session.narrative.state?.storyGraph.nodes["c2"] != nil, "恢复后 c2 应存在")
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.headNodeID, "c2", "恢复后头节点应为 c2")
                    try SelfCheckRunner.expectEqual(restoredState?.facts(for: "char_lin").first?.value, "暗室", "恢复后事实应一致")
                    try SelfCheckRunner.expectEqual(restoredState?.beliefs(for: "char_lin").first?.believedTruth, "已打开", "恢复后认知应一致")

                    try session.narrative.addPlotBeat(summary: "夜探：地窖试探")
                    _ = session.narrative.pruneStoryNodes(
                        forMessageIDs: ["msg_u_3"],
                        removedUserContents: ["夜探：地窖试探（触发伏笔）"]
                    )
                    try SelfCheckRunner.expectEqual(session.narrative.state?.storyGraph.headNodeID, "c2", "撤回规划消息后头节点应退回 c2")
                    try SelfCheckRunner.expect(
                        !(session.narrative.state?.storyGraph.nodes.values.contains { $0.summary == "夜探：地窖试探" } ?? false),
                        "未动笔的同名规划节拍应被清理"
                    )
                    return "撤回修剪恢复 + 规划节拍清理 ok"
                }
            },

            // 验证待补抽队列与激活 POV 视角经 manifest 加密往返持久化。
            .concurrent("narrative.manifestPersistence") {
                try SelfCheckRunner.withTempDirectory("mem-upgrade") { tempRoot in
                    let files = FileStore(root: tempRoot)
                    var ws = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "root"))
                    ws.pendingSyncNodeIDs = ["main_1", "main_2"]
                    ws.activePOVCharacterID = "c_lin"
                    try files.narrative.saveWorkspace(ws, projectID: "mem_p1")
                    guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "mem_p1") else {
                        throw SelfCheckRunner.Failure(message: "manifest 持久化后未能加载工作区")
                    }
                    try SelfCheckRunner.expectEqual(reloaded.pendingSyncNodeIDs, ["main_1", "main_2"], "待补抽节点队列必须经 manifest 往返持久化")
                    try SelfCheckRunner.expectEqual(reloaded.activePOVCharacterID, "c_lin", "激活 POV 视角必须经 manifest 往返持久化")
                    return "POV/脏队列 manifest 持久化 ok"
                }
            },
        ]
    }
}
#endif
