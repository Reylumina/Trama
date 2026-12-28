#if DEBUG
import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativePersistenceAndEventsChecks() {
        // 验证分片持久化、线性时间线直写、内容快照判等与整图替换。
        SelfCheckRunner.check("narrative.shardedPersistenceAndRevisions") {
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
                let manifestURL = storeDir.appendingPathComponent("manifest.json")
                let pyramidURL = storeDir.appendingPathComponent("pyramid.json")
                let ledgersURL = storeDir.appendingPathComponent("ledgers.json")
                let entityURL = files.narrative.entityFileURL(entityID: "e_lin", projectID: projectID)
                let shardURLs = [graphURL, manifestURL, pyramidURL, ledgersURL, entityURL]
                try SelfCheckRunner.expect(
                    try shardURLs.allSatisfy { url in
                        guard FileManager.default.fileExists(atPath: url.path) else { return false }
                        return PayloadCipher.isEncrypted(try Data(contentsOf: url))
                    },
                    "剧情时间线、账本、金字塔、实体与 manifest 分片必须全部加密落盘"
                )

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
                try SelfCheckRunner.expect(
                    decodedDiskGraph.headNodeID == "n2"
                        && decodedDiskGraph.nodes["n2"]?.parentID == "n1",
                    "剧情时间线变更应直接加密写回 story_graph.json"
                )

                guard case .loaded(let loaded2) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                    throw StoreStateError.notLoaded
                }
                try SelfCheckRunner.expect(
                    loaded2 == ws2 && loaded2.storyGraph.headNodeID == "n2" && loaded2.storyGraph.nodes.count == 3,
                    "重载分片后工作区应与内存语义完全一致"
                )

                var ws3 = ws2
                _ = ws3.storyGraph.pruneSubtree { $0.id == "n2" }
                ws3.revision &+= 1
                try files.narrative.saveWorkspace(ws3, previous: ws2, projectID: projectID)
                guard case .loaded(let reloadedPruned) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                    throw StoreStateError.notLoaded
                }
                try SelfCheckRunner.expect(
                    reloadedPruned.storyGraph.headNodeID == "n1"
                        && reloadedPruned.storyGraph.nodes["n2"] == nil,
                    "剪枝删除节点后 story_graph.json 必须反映最新时间线"
                )

                let baseWS = ws3
                try SelfCheckRunner.expect(baseWS.hasSameRevision(as: baseWS), "相同 revision 应判定为一致")
                var editedEntityWS = baseWS
                editedEntityWS.entityPages["e_new"] = EntityPage(id: "e_new", kind: .lore, name: "海禁")
                editedEntityWS.revision &+= 1
                try SelfCheckRunner.expect(!editedEntityWS.hasSameRevision(as: baseWS), "递增 revision 后必须判定为已变更")

                var wsOrigZero = NarrativeState(
                    storyGraph: StoryGraph.makeInitial(rootID: "r0", summary: "原开篇", now: t0)
                )
                try wsOrigZero.synchronizeMaterializedHead()
                try files.narrative.saveWorkspace(wsOrigZero, previous: nil, projectID: "shard_replace")
                var wsReplacedZero = wsOrigZero
                wsReplacedZero.storyGraph = StoryGraph.makeInitial(rootID: "r0", summary: "重置新开篇", now: t0)
                wsReplacedZero.revision &+= 1
                try SelfCheckRunner.expect(!wsReplacedZero.hasSameRevision(as: wsOrigZero), "整图替换递增 revision 后必须判定为已变更")
                try files.narrative.saveWorkspace(wsReplacedZero, previous: wsOrigZero, projectID: "shard_replace")
                if case .loaded(let reloadedReplaced) = files.narrative.loadWorkspaceState(projectID: "shard_replace") {
                    try SelfCheckRunner.expect(
                        reloadedReplaced.storyGraph.nodes["r0"]?.summary == "重置新开篇",
                        "整图替换后必须真实覆盖落盘"
                    )
                } else {
                    throw StoreStateError.notLoaded
                }

                return "分片加密落盘 + 时间线直写 + 剪枝同步 + 整图替换与 revision 判等 ok"
            }
        }

        // 验证关键事件持久化往返及过时认知冲突审计保留角色信息差盲区。
        SelfCheckRunner.check("narrative.episodicPersistenceAndStaleBeliefAudit") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            let decodedEmptyDelta = try JSONDecoder().decode(
                PlotNodeDelta.self,
                from: try JSONEncoder().encode(PlotNodeDelta())
            )
            try SelfCheckRunner.expect(
                decodedEmptyDelta == PlotNodeDelta(),
                "PlotNodeDelta 应支持 Codable 往返"
            )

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
                        EpistemicBelief(
                            id: "b_shen_blindspot",
                            characterID: "c_lin",
                            topic: "沈清秋立场盲区",
                            believedTruth: "误以为沈清秋仍不知情",
                            knowsSecret: false,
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
            try branchGraph.appendNode(
                PlotNode(
                    id: "n_branch_b",
                    parentID: "root",
                    createdAt: t0.addingTimeInterval(40)
                ),
                moveHead: false
            )
            var auditWS = NarrativeState(storyGraph: branchGraph)
            try auditWS.synchronizeMaterializedHead()

            let auditReport = try MemoryAuditor.audit(
                workspace: auditWS,
                manuscriptPages: ["沈清秋已识破伪装。"]
            )
            guard let staleFinding = auditReport.findings.first(where: { $0.kind == .staleBelief }) else {
                throw StoreStateError.notLoaded
            }
            try SelfCheckRunner.expect(
                WorldAuditTools.canSyncLatestFact(for: staleFinding, workspace: auditWS),
                "attribute 与 topic 非完全同名时也应检出 staleBelief 并支持同步最新事实"
            )
            let syncedCount = try MemoryAuditor.applyCleanup(
                findings: [staleFinding],
                workspace: &auditWS
            )
            try SelfCheckRunner.expect(
                syncedCount == 1
                    && auditWS.currentState().beliefs(for: "c_lin").first(where: { $0.id == "b_shen_stance" })?.believedTruth == "沈清秋已识破伪装"
                    && auditWS.currentState().beliefs(for: "c_lin").first(where: { $0.id == "b_shen_blindspot" })?.believedTruth == "误以为沈清秋仍不知情",
                "同步清理应只更新已知情角色的过时认知，严禁抹平 knowsSecret=false 的角色信息差盲区"
            )

            return try SelfCheckRunner.withTempDirectory("episodic-check") { tempRoot in
                let files = FileStore(root: tempRoot)
                try files.narrative.saveWorkspace(auditWS, projectID: "ep_store")
                if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "ep_store") {
                    try SelfCheckRunner.expect(reloaded.episodicEvents["evt_branch_a"]?.title == "A线暗杀危机", "关键事件必须经加密 ledgers.json 往返持久化")
                } else {
                    throw StoreStateError.notLoaded
                }

                return "关键事件持久化 + 认知冲突审计保留盲区 ok"
            }
        }

        // 验证旧档回流隔离、ReFold 无工具提示与撤回边界清理、语境改写与局部锚点调整。
        SelfCheckRunner.check("narrative.conflictFixesAndContextRewrite") {
            let t0 = Date(timeIntervalSince1970: 1_795_400_000)
            return try SelfCheckRunner.withTempDirectory("conflict-fixes") { root in
                let files = FileStore(root: root)

                let payload = ProjectPayload(
                    manuscript: "雾港夜雨中，林昭收起了铜钥匙。\n\n远处传来沈清秋的脚步声。",
                    messages: [
                        ChatMessage(id: "m0", role: .user, content: String(repeating: "旧要求甲。", count: 50)),
                        ChatMessage(id: "m1", role: .assistant, content: String(repeating: "旧草稿甲。", count: 50)),
                        ChatMessage(id: "m2", role: .user, content: String(repeating: "旧要求乙。", count: 50)),
                        ChatMessage(id: "m3", role: .assistant, content: "短回复", createdAt: t0),
                        ChatMessage(id: "m4", role: .user, content: "继续", createdAt: t0),
                        ChatMessage(id: "m5", role: .assistant, content: "收到", createdAt: t0),
                    ]
                )
                let session = ProjectSession(
                    project: Project(id: "conflict-book", title: "冲突修复验证"),
                    payload: payload,
                    store: files,
                    readOnly: true
                )

                // 1. 删除实体后默认 syncWorldChangesIntoNarrativeState 不得复活旧人物；清空仿写模板应同步清空工作区。
                var ws = session.narrative.ensureState()
                ws.applyLedgerDelta(
                    PlotNodeDelta(
                        entityPageUpserts: [EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "新人物")]
                    ),
                    sourceNodeID: ws.storyGraph.headNodeID
                )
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
                try SelfCheckRunner.expect(
                    afterDefaultSync.currentState().entityPages["c_ghost"] == nil
                        && afterDefaultSync.preservedStyle.styleTemplate.isEmpty,
                    "更新仿写模板不得复活已删实体，且清空 styleTemplate 后应保持模板为空"
                )

                // 2. 无工具模式下 ReFold 不得泄露 restore_turn，且撤回消息应清理受影响区间的折叠边界与存根。
                let noToolHistory: [LLMMessage] = [
                    .user(String(repeating: "轮次零。", count: 55)),
                    .assistant(String(repeating: "轮次一。", count: 55)),
                    .user(String(repeating: "轮次二。", count: 55)),
                    .assistant("短保留一"),
                    .user("短保留二"),
                    .assistant("短保留三"),
                    .user("短保留四"),
                    .assistant("短保留五"),
                    .user("短保留六"),
                ]
                let noToolPlan = ReFoldManager.apply(
                    history: noToolHistory,
                    boundary: ReFoldBoundary(boundaryTurnIndex: 3, stride: 3),
                    effectiveInputBudget: 2_000,
                    allowRestoreTool: false
                )
                let noToolJoined = noToolPlan.messages.map(\.content).joined(separator: "\n")
                try SelfCheckRunner.expect(
                    !noToolJoined.contains("restore_turn") && noToolPlan.foldedTurnCount > 0,
                    "禁用工具时 ReFold 存根不得出现 restore_turn 工具提示"
                )

                _ = session.conversation.withdraw(from: "m2")
                let invalidatedBoundary = session.narrative.ensureState().reFoldBoundary
                try SelfCheckRunner.expect(
                    invalidatedBoundary.boundaryTurnIndex == 0
                        && invalidatedBoundary.foldedStepNotes.isEmpty
                        && invalidatedBoundary.deduplicatedStubs.isEmpty,
                    "撤回早期消息后必须清理从该位置起的 ReFoldBoundary 与旧存根"
                )

                // 3. 语境感知改写提示词应带上前/下文衔接、规则、在场角色与仿写模板。
                var rewriteWS = session.narrative.ensureState()
                rewriteWS.preservedStyle = StyleDistillation(styleTemplate: "短句动作流")
                let fullManuscript = "雾港夜雨敲着码头石阶，林昭攥紧掌心半枚残令。\n\n他在街角停步回头。\n\n对面楼上沈清秋正冷眼看着。"
                let targetText = "他在街角停步回头。"
                let targetRange = (fullManuscript as NSString).range(of: targetText)
                let rewriteMessages = ContextOrchestrator.buildRewritePrompt(
                    workspace: rewriteWS,
                    manuscript: fullManuscript,
                    range: targetRange,
                    selection: targetText,
                    instruction: "写得更有压迫感",
                    config: NarrativePromptConfig(globalPreset: "保持克制冷峻")
                )
                let rewriteJoined = rewriteMessages.map(\.content).joined(separator: "\n")
                try SelfCheckRunner.expect(
                    rewriteJoined.contains("短句动作流")
                        && rewriteJoined.contains("保持克制冷峻")
                        && rewriteJoined.contains("林昭")
                        && rewriteJoined.contains("【上文衔接")
                        && rewriteJoined.contains("【下文衔接")
                        && rewriteJoined.contains("【待改写片段】"),
                    "语境改写提示词应注入仿写模板、写作规则、在场人物与前后文衔接片段"
                )

                // 4. 局部改写后 AnchorIndex 应删除改写区旧锚点并精确平移下游偏移。
                var anchorIndex = AnchorIndex(
                    version: 1,
                    anchors: [
                        MechanicalAnchor(
                            id: "anc_before",
                            kind: .artifactOrCount,
                            surfaceText: "铜钥匙",
                            span: TextSpanAnchor.make(utf16Start: 12, utf16Length: 3, quote: "铜钥匙")
                        ),
                        MechanicalAnchor(
                            id: "anc_inside",
                            kind: .timeMarker,
                            surfaceText: "三更",
                            span: TextSpanAnchor.make(utf16Start: 80, utf16Length: 2, quote: "三更")
                        ),
                        MechanicalAnchor(
                            id: "anc_after",
                            kind: .location,
                            surfaceText: "松鹤楼",
                            span: TextSpanAnchor.make(utf16Start: 200, utf16Length: 3, quote: "松鹤楼")
                        ),
                    ],
                    indexedUTF16Length: 240
                )
                let editRange = NSRange(location: 75, length: 10)
                let replacement = "次日破晓前林昭重新检查了门闩"
                let sampleUpdated = String(repeating: "甲", count: 75)
                    + replacement
                    + String(repeating: "乙", count: 240 - 85)
                anchorIndex.adjustForEdit(
                    range: editRange,
                    replacementUTF16Length: (replacement as NSString).length,
                    updatedText: sampleUpdated,
                    knownEntities: []
                )
                let delta = (replacement as NSString).length - editRange.length
                let shiftedAfter = anchorIndex.anchors.first { $0.surfaceText == "松鹤楼" }
                try SelfCheckRunner.expect(
                    anchorIndex.anchors.contains { $0.surfaceText == "铜钥匙" && $0.span.utf16Start == 12 }
                        && !anchorIndex.anchors.contains { $0.surfaceText == "三更" }
                        && shiftedAfter?.span.utf16Start == 200 + delta
                        && anchorIndex.indexedUTF16Length == (sampleUpdated as NSString).length,
                    "局部改写应移除窗口内旧锚点、平移下游锚点并保持前缀锚点稳定"
                )

                return "旧档隔离 + ReFold无工具与撤回清理 + 语境改写 + 锚点局部调整 ok"
            }
        }

    }
}
#endif
