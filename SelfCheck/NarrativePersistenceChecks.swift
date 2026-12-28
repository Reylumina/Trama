#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    static func narrativePersistenceAndEventCases() -> [SelfCheckRunner.CheckCase] {
        [
            // 验证分片持久化、线性时间线直写、内容快照判等与整图替换。
            .concurrent("narrative.shardedPersistenceAndRevisions") {
                try SelfCheckRunner.withTempDirectory("shard-check") { rootDir in
                    let files = FileStore(root: rootDir)
                    let projectID = "shard_p1"
                    let t0 = Date(timeIntervalSince1970: 1_796_200_000)

                    var graph1 = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
                    try graph1.appendNode(
                        PlotNode(id: "n1", parentID: "root", summary: "入城", createdAt: t0.addingTimeInterval(10))
                    )
                    var ws1 = NarrativeState(storyGraph: graph1)
                    try ws1.synchronizeMaterializedHead()
                    ws1.entityPages["e_lin"] = EntityPage(id: "e_lin", kind: .character, name: "林昭", updatedAt: t0)
                    try files.narrative.saveWorkspace(ws1, previous: nil, projectID: projectID)

                    let storeDir = files.narrative.narrativeDirectory(projectID)
                    let graphURL = storeDir.appendingPathComponent("story_graph.json")
                    let shardURLs = [
                        graphURL,
                        storeDir.appendingPathComponent("manifest.json"),
                        storeDir.appendingPathComponent("pyramid.json"),
                        storeDir.appendingPathComponent("ledgers.json"),
                        files.narrative.entityFileURL(entityID: "e_lin", projectID: projectID),
                    ]
                    for url in shardURLs {
                        try SelfCheckRunner.expect(FileManager.default.fileExists(atPath: url.path), "分片缺失：\(url.lastPathComponent)")
                        try SelfCheckRunner.expect(PayloadCipher.isEncrypted(try Data(contentsOf: url)), "分片必须加密：\(url.lastPathComponent)")
                    }

                    var ws2 = ws1
                    try ws2.storyGraph.appendNode(
                        PlotNode(id: "n2", parentID: "n1", summary: "夜探码头", createdAt: t0.addingTimeInterval(20))
                    )
                    ws2.revision &+= 1
                    try SelfCheckRunner.expect(!ws2.hasSameRevision(as: ws1), "递增 revision 后必须判定为已变更")
                    try files.narrative.saveWorkspace(ws2, previous: ws1, projectID: projectID)

                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    let plainGraphData = try PayloadCipher.open(try Data(contentsOf: graphURL))
                    let decodedDiskGraph = try decoder.decode(StoryGraph.self, from: plainGraphData)
                    try SelfCheckRunner.expectEqual(decodedDiskGraph.headNodeID, "n2", "story_graph.json headNodeID 未更新")
                    try SelfCheckRunner.expectEqual(decodedDiskGraph.nodes["n2"]?.parentID, "n1", "story_graph.json parentID 不对")

                    guard case .loaded(let loaded2) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                        throw SelfCheckRunner.Failure(message: "重载分片失败")
                    }
                    try SelfCheckRunner.expectEqual(loaded2, ws2, "重载分片后工作区应与内存语义完全一致")

                    var ws3 = ws2
                    _ = ws3.storyGraph.pruneSubtree { $0.id == "n2" }
                    ws3.revision &+= 1
                    try files.narrative.saveWorkspace(ws3, previous: ws2, projectID: projectID)
                    guard case .loaded(let reloadedPruned) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                        throw SelfCheckRunner.Failure(message: "剪枝后重载分片失败")
                    }
                    try SelfCheckRunner.expectEqual(reloadedPruned.storyGraph.headNodeID, "n1", "剪枝删除节点后 headNodeID 未更新")
                    try SelfCheckRunner.expect(reloadedPruned.storyGraph.nodes["n2"] == nil, "剪枝删除节点后 n2 不应存在")

                    var wsOrigZero = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "r0", summary: "原开篇", now: t0))
                    try wsOrigZero.synchronizeMaterializedHead()
                    try files.narrative.saveWorkspace(wsOrigZero, previous: nil, projectID: "shard_replace")
                    var wsReplacedZero = wsOrigZero
                    wsReplacedZero.storyGraph = StoryGraph.makeInitial(rootID: "r0", summary: "重置新开篇", now: t0)
                    wsReplacedZero.revision &+= 1
                    try files.narrative.saveWorkspace(wsReplacedZero, previous: wsOrigZero, projectID: "shard_replace")
                    guard case .loaded(let reloadedReplaced) = files.narrative.loadWorkspaceState(projectID: "shard_replace") else {
                        throw SelfCheckRunner.Failure(message: "整图替换后未能加载")
                    }
                    try SelfCheckRunner.expectEqual(reloadedReplaced.storyGraph.nodes["r0"]?.summary, "重置新开篇", "整图替换后必须真实覆盖落盘")
                    return "分片加密落盘 + 时间线直写 + 剪枝同步 + 整图替换 ok"
                }
            },

            // 验证关键事件经加密 ledgers.json 持久化及宿主 WorldAuditTools 同步判定。
            .concurrent("narrative.episodicPersistenceAndAuditSync") {
                let t0 = Date(timeIntervalSince1970: 1_796_500_000)
                var branchGraph = StoryGraph.makeInitial(
                    rootID: "root",
                    initialDelta: PlotNodeDelta(
                        entityPageUpserts: [EntityPage(id: "c_lin", kind: .character, name: "林昭")],
                        epistemicBeliefs: [
                            EpistemicBelief(
                                id: "b_shen_stance",
                                characterID: "c_lin",
                                topic: "沈清秋立场",
                                believedTruth: "已知沈清秋在暗中调查",
                                knowsSecret: true,
                                authority: .canonProseQuote,
                                updatedAtNodeID: "root",
                                updatedAt: t0
                            ),
                        ]
                    ),
                    now: t0
                )
                try branchGraph.appendNode(
                    PlotNode(
                        id: "n_branch_a",
                        parentID: "root",
                        delta: PlotNodeDelta(
                            factEvents: [
                                WorldFactEvent(
                                    id: "f_shen_revealed",
                                    entityID: "c_lin",
                                    attribute: "relation:沈清秋",
                                    value: "沈清秋已识破伪装",
                                    nodeID: "n_branch_a",
                                    authority: .canonProseQuote,
                                    quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "沈清秋已识破伪装"),
                                    createdAt: t0.addingTimeInterval(30)
                                )
                            ],
                            episodicEvents: [
                                EpisodicEvent(
                                    id: "evt_branch_a",
                                    title: "A线暗杀危机",
                                    participantEntityIDs: ["c_lin"],
                                    status: .ongoing,
                                    nodeID: "n_branch_a",
                                    updatedAt: t0.addingTimeInterval(30)
                                )
                            ]
                        ),
                        createdAt: t0.addingTimeInterval(30)
                    )
                )
                var auditWS = NarrativeState(storyGraph: branchGraph)
                try auditWS.synchronizeMaterializedHead()

                let auditReport = try MemoryAuditor.audit(
                    workspace: auditWS,
                    manuscriptPages: ["沈清秋已识破伪装。"]
                )
                let staleFinding = try SelfCheckRunner.expectUnwrap(
                    auditReport.findings.first { $0.kind == .staleBelief },
                    "应检出 staleBelief"
                )
                try SelfCheckRunner.expect(
                    WorldAuditTools.canSyncLatestFact(for: staleFinding, workspace: auditWS),
                    "WorldAuditTools 应支持同步最新事实"
                )

                return try SelfCheckRunner.withTempDirectory("episodic-check") { tempRoot in
                    let files = FileStore(root: tempRoot)
                    try files.narrative.saveWorkspace(auditWS, projectID: "ep_store")
                    guard case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "ep_store") else {
                        throw SelfCheckRunner.Failure(message: "关键事件持久化后未能加载")
                    }
                    try SelfCheckRunner.expectEqual(
                        reloaded.episodicEvents["evt_branch_a"]?.title,
                        "A线暗杀危机",
                        "关键事件必须经加密 ledgers.json 往返持久化"
                    )
                    return "关键事件持久化 + WorldAuditTools 同步判定 ok"
                }
            },

            // 验证更新仿写模板不复活已删实体，以及撤回早期消息清理 ReFoldBoundary 与存根。
            .mainActor("narrative.styleSyncNoGhostRevivalAndWithdrawClearsReFold") {
                try SelfCheckRunner.withTempDirectory("conflict-fixes") { root in
                    let files = FileStore(root: root)
                    let payload = ProjectPayload(
                        manuscript: "雾港夜雨中，林昭收起了铜钥匙。",
                        messages: [
                            ChatMessage(id: "m0", role: .user, content: "旧要求甲"),
                            ChatMessage(id: "m1", role: .assistant, content: "旧草稿甲"),
                            ChatMessage(id: "m2", role: .user, content: "旧要求乙"),
                            ChatMessage(id: "m3", role: .assistant, content: "短回复"),
                        ]
                    )
                    let session = ProjectSession(
                        project: Project(id: "conflict-book", title: "冲突修复验证"),
                        payload: payload,
                        store: files,
                        readOnly: true
                    )

                    var ws = session.narrative.ensureState()
                    ws.applyLedgerDelta(
                        PlotNodeDelta(
                            entityPageUpserts: [
                                EntityPage(id: "c_ghost", kind: .character, name: "旧人物", identity: "旧档残余", enabled: false)
                            ]
                        ),
                        sourceNodeID: ws.storyGraph.headNodeID
                    )
                    _ = ws.deleteEntityPage(id: "c_ghost")
                    ws.reFoldBoundary = ReFoldBoundary(
                        boundaryTurnIndex: 3,
                        stride: 3,
                        foldedStepNotes: [0: "[已折叠步骤 #0]", 2: "[已折叠步骤 #2]"],
                        deduplicatedStubs: [1: "step:0"]
                    )
                    session.narrative.noteUpdated(ws)

                    session.narrative.updateStyleTemplate("")
                    let afterDefaultSync = session.narrative.ensureState()
                    try SelfCheckRunner.expect(afterDefaultSync.currentState().entityPages["c_ghost"] == nil, "更新仿写模板不得复活已删实体")
                    try SelfCheckRunner.expect(afterDefaultSync.preservedStyle.styleTemplate.isEmpty, "清空 styleTemplate 后应保持为空")

                    _ = session.conversation.withdraw(from: "m2")
                    let invalidatedBoundary = session.narrative.ensureState().reFoldBoundary
                    try SelfCheckRunner.expectEqual(invalidatedBoundary.boundaryTurnIndex, 0, "撤回早期消息后应归零 boundaryTurnIndex")
                    try SelfCheckRunner.expect(invalidatedBoundary.foldedStepNotes.isEmpty, "撤回早期消息后应清空 foldedStepNotes")
                    try SelfCheckRunner.expect(invalidatedBoundary.deduplicatedStubs.isEmpty, "撤回早期消息后应清空 deduplicatedStubs")
                    return "旧档防复活 + 撤回清理 ReFoldBoundary ok"
                }
            },
        ]
    }
}
#endif
