import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreNarrativeKit 核心账本与剧情图", .tags(.narrative))
struct CoreNarrativeKitTests {

    @Test("StoryGraph 分支追加与子树剪枝")
    func storyGraphBranchAndPrune() throws {
        var graph = StoryGraph.makeInitial(summary: "雨夜入城")
        let branchA = PlotNode(
            id: "n1",
            parentID: graph.rootNodeID,
            origin: .userCommit,
            summary: "叩门"
        )
        let branchB = PlotNode(
            id: "n2",
            parentID: "n1",
            origin: .userCommit,
            summary: "翻墙"
        )
        try graph.appendNode(branchA)
        try graph.appendNode(branchB)
        #expect(graph.headNodeID == "n2")
        #expect(graph.nodes.count == 3)

        let removed = graph.pruneSubtree { $0.id == "n1" }
        #expect(removed.count == 2)
        #expect(graph.headNodeID == graph.rootNodeID)
        #expect(graph.nodes.count == 1)
    }

    @Test("StateReducer 账本物化与权威等级覆写")
    func stateReducerMaterialization() {
        var snapshot = StateReducer.emptyState(rootNodeID: "root")
        let hero = EntityPage(id: "e_hero", kind: .character, name: "林舟")
        let fact1 = WorldFactEvent(
            id: "f1",
            entityID: "e_hero",
            attribute: "location",
            value: "南城",
            nodeID: "n1",
            authority: .canonProseQuote
        )
        let fact2 = WorldFactEvent(
            id: "f2",
            entityID: "e_hero",
            attribute: "location",
            value: "北门",
            nodeID: "n2",
            authority: .authorDirective,
            supersedesEventID: "f1"
        )
        StateReducer.apply(
            delta: PlotNodeDelta(entityPageUpserts: [hero], factEvents: [fact1]),
            nodeID: "n1",
            to: &snapshot
        )
        StateReducer.apply(delta: PlotNodeDelta(factEvents: [fact2]), nodeID: "n2", to: &snapshot)

        let active = snapshot.activeFacts.values.filter { $0.entityID == "e_hero" && !$0.isRetracted }
        #expect(active.count == 1)
        #expect(active.first?.value == "北门")
    }

    @Test("POVBlindSpotFilter 信息差保护")
    func povBlindSpotFiltering() {
        let secret = EpistemicBelief(
            id: "b1",
            characterID: "e_hero",
            topic: "暗杀者身份",
            believedTruth: "周管事其实是内鬼",
            knowsSecret: false,
            authority: .canonProseQuote,
            updatedAtNodeID: "n1"
        )
        let filter = POVBlindSpotFilter(povCharacterID: "e_hero", blindSpots: [secret])
        #expect(filter.masks(text: "档案揭示了暗杀者身份的真相。"))
        #expect(!filter.masks(text: "走廊尽头的油灯熄灭了。"))
    }

    @Test("JSONExtract 围栏提取")
    func jsonExtractFenced() throws {
        let raw = """
        说明文字
        ```json
        {"ok": true, "count": 2}
        ```
        尾部注释
        """
        let extracted = try #require(JSONExtract.extractFirstJSONObject(from: raw))
        let value = try #require(JSONValue.parse(extracted))
        #expect(value["ok"]?.boolValue == true)
        #expect(value["count"]?.intValue == 2)
    }

    @Test("ProseStyleLinter 对话引号隔离")
    func proseStyleLinterIsolatesDialogue() {
        let dialogue = "“他微微一愣，不禁喃喃自语，她微微一愣，不禁皱眉。”"
        let narration = String(repeating: "石阶潮湿，灯影微晃，雨声落进檐角。", count: 6)
        let prose = dialogue + narration
        let report = ProseStyleLinter.lint(prose)
        // 对白引号内高频词不应被标记进 flaggedSpans
        #expect(report.flaggedSpans.allSatisfy { !dialogue.contains($0.quote) })
    }

    @Test("MemoryAuditor 审计空工作区无异常")
    func memoryAuditorEmptyWorkspace() throws {
        let workspace = NarrativeState()
        let report = try MemoryAuditor.audit(workspace: workspace)
        #expect(report.findings.isEmpty)
    }

    @Test("StoryGraph 线性时间线顺序、环/重复/断链防护与后代检索")
    func storyGraphLinearGuard() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_000_000)
        var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
        try graph.appendNode(PlotNode(id: "n1", parentID: "root", summary: "入城", createdAt: t0.addingTimeInterval(10)))
        try graph.appendNode(PlotNode(id: "n2", parentID: "n1", summary: "夜探", createdAt: t0.addingTimeInterval(20)))

        #expect(try graph.lineage(to: "n2").map(\.id) == ["root", "n1", "n2"])
        #expect(graph.descendants(of: "n1").map(\.id) == ["n2"])

        #expect {
            try graph.appendNode(PlotNode(id: "loop", parentID: "loop"))
        } throws: { error in
            if case StoryGraphError.cycleDetected = error { return true }
            return false
        }
        #expect(throws: StoryGraphError.duplicateNodeID("n1")) {
            try graph.appendNode(PlotNode(id: "n1", parentID: "root"))
        }
        #expect {
            try graph.appendNode(PlotNode(id: "orphan", parentID: "ghost"))
        } throws: { error in
            if case StoryGraphError.missingParent = error { return true }
            return false
        }

        var malformed = graph
        malformed.nodes["root"]?.parentID = "n2"
        #expect {
            _ = try malformed.lineage(to: "n2")
        } throws: { error in
            if case StoryGraphError.cycleDetected = error { return true }
            return false
        }
    }

    @Test("线性重放、客观事实与角色认知分离及剪枝后账本重对齐")
    func linearReplayAndPruneRealign() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_100_000)
        let linEntity = EntityPage(
            id: "c_lin",
            kind: .character,
            name: "林昭",
            aliases: ["阿昭"],
            summary: "旧书店店主",
            voiceProfile: "短句克制，少用虚词",
            hardBoundaries: ["绝不在外人面前暴露左手旧伤"]
        )
        let rootDelta = PlotNodeDelta(
            entityPageUpserts: [linEntity],
            factEvents: [
                WorldFactEvent(
                    id: "f_loc_root",
                    entityID: "c_lin",
                    attribute: FactAttribute.Key.location,
                    value: "雾港旧书店",
                    nodeID: "root",
                    authority: .canonProseQuote,
                    quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 10, quote: "林昭坐在雾港旧书店柜台后"),
                    createdAt: t0
                )
            ],
            epistemicBeliefs: [
                EpistemicBelief(
                    id: "b_seal_root",
                    characterID: "c_lin",
                    topic: "玄铁令",
                    believedTruth: "只当是寻常铁牌当物",
                    knowsSecret: false,
                    authority: .canonProseQuote,
                    updatedAtNodeID: "root",
                    updatedAt: t0
                )
            ],
            threadEvents: [
                ProspectiveThreadEvent(
                    id: "te_plant_seal",
                    threadID: "th_seal",
                    kind: .plant,
                    goal: "玄铁令引出南疆旧部",
                    activationCue: "雨夜访客亮出同源家徽",
                    recurrence: .once,
                    relatedEntityIDs: ["c_lin"],
                    authority: .canonProseQuote,
                    nodeID: "root",
                    createdAt: t0
                )
            ],
            pyramidPatch: NarrativePyramidPatch(addedVolumeOneLiners: ["第一卷：雾港起风"])
        )

        var graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)
        try graph.appendNode(PlotNode(
            id: "a1",
            parentID: "root",
            delta: PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc_a1",
                        entityID: "c_lin",
                        attribute: FactAttribute.Key.location,
                        value: "南疆祭坛",
                        nodeID: "a1",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(30)
                    )
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_seal_a1",
                        characterID: "c_lin",
                        topic: "玄铁令",
                        believedTruth: "确认其为南疆王族失落的调兵符",
                        knowsSecret: true,
                        authority: .canonProseQuote,
                        updatedAtNodeID: "a1",
                        updatedAt: t0.addingTimeInterval(30)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_ready_seal",
                        threadID: "th_seal",
                        kind: .promoteReady,
                        authority: .canonProseQuote,
                        nodeID: "a1",
                        createdAt: t0.addingTimeInterval(30)
                    )
                ]
            ),
            createdAt: t0.addingTimeInterval(30)
        ))
        try graph.appendNode(PlotNode(
            id: "a2",
            parentID: "a1",
            delta: PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_cond_a2",
                        entityID: "c_lin",
                        attribute: FactAttribute.Key.condition,
                        value: "右肩中箭",
                        nodeID: "a2",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(60)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_enacted_seal",
                        threadID: "th_seal",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "a2",
                        createdAt: t0.addingTimeInterval(60)
                    )
                ]
            ),
            createdAt: t0.addingTimeInterval(60)
        ))

        let stateA2 = try graph.replay(to: "a2")
        #expect(stateA2.facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.location })?.value == "南疆祭坛")
        #expect(stateA2.facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.condition })?.value == "右肩中箭")
        #expect(stateA2.beliefs(for: "c_lin").first?.knowsSecret == true)
        #expect(stateA2.threads["th_seal"]?.state == .enacted)
        let md = stateA2.entityPages["c_lin"]?.renderedMarkdown(
            resolvedFacts: stateA2.facts(for: "c_lin"),
            beliefs: stateA2.beliefs(for: "c_lin")
        ) ?? ""
        #expect(md.contains("南疆祭坛") && md.contains("南疆王族失落的调兵符"))

        var workspace = NarrativeState(storyGraph: graph)
        try workspace.synchronizeMaterializedHead()
        #expect(workspace.currentState().facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.condition })?.value == "右肩中箭")

        let pruned = workspace.storyGraph.pruneSubtree { $0.id == "a2" }
        #expect(pruned.count == 1)
        #expect(workspace.storyGraph.headNodeID == "a1")
        workspace.realignLedgersToHead()
        let realigned = workspace.currentState()
        #expect(realigned.facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.location })?.value == "南疆祭坛")
        #expect(realigned.facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.condition }) == nil)
        #expect(realigned.beliefs(for: "c_lin").first?.knowsSecret == true)
        #expect(realigned.threads["th_seal"]?.state == .ready)

        let stateRoot = try graph.replay(to: "root")
        #expect(stateRoot.facts(for: "c_lin").first?.value == "雾港旧书店")
        #expect(stateRoot.facts(for: "c_lin").first(where: { $0.attribute == FactAttribute.Key.condition }) == nil)
        #expect(stateRoot.beliefs(for: "c_lin").first?.knowsSecret == false)
        #expect(stateRoot.threads["th_seal"]?.state == .pending)
    }

    @Test("三级权威仲裁优先级、温和冲突标警与一次性伏笔重入锁止")
    func authorityRankProtection() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_200_000)
        let rootDelta = PlotNodeDelta(
            entityPageUpserts: [EntityPage(id: "c_lin", kind: .character, name: "林昭")],
            factEvents: [
                WorldFactEvent(
                    id: "f_auth_loc",
                    entityID: "c_lin",
                    attribute: FactAttribute.Key.location,
                    value: "洛阳古塔",
                    nodeID: "root",
                    authority: .authorDirective,
                    createdAt: t0
                )
            ],
            epistemicBeliefs: [
                EpistemicBelief(
                    id: "b_auth",
                    characterID: "c_lin",
                    topic: "师父下落",
                    believedTruth: "仍在北境闭关",
                    knowsSecret: true,
                    authority: .authorDirective,
                    updatedAtNodeID: "root",
                    updatedAt: t0
                )
            ],
            threadEvents: [
                ProspectiveThreadEvent(
                    id: "te_once_p", threadID: "th_once", kind: .plant, goal: "古塔钟声示警",
                    recurrence: .once, relatedEntityIDs: ["c_lin"], authority: .canonProseQuote, nodeID: "root", createdAt: t0
                ),
                ProspectiveThreadEvent(
                    id: "te_once_e", threadID: "th_once", kind: .markEnacted,
                    authority: .canonProseQuote, nodeID: "root", createdAt: t0
                ),
                ProspectiveThreadEvent(
                    id: "te_rec_p", threadID: "th_rec", kind: .plant, goal: "月圆夜旧疾复发",
                    recurrence: .recurring, relatedEntityIDs: ["c_lin"], authority: .canonProseQuote, nodeID: "root", createdAt: t0
                ),
                ProspectiveThreadEvent(
                    id: "te_rec_e", threadID: "th_rec", kind: .markEnacted,
                    authority: .canonProseQuote, nodeID: "root", createdAt: t0
                ),
            ]
        )

        var graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)
        try graph.appendNode(PlotNode(
            id: "n1",
            parentID: "root",
            delta: PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(id: "f_ai_loc", entityID: "c_lin", attribute: FactAttribute.Key.location, value: "街头客栈", nodeID: "n1", authority: .inferredByAI, createdAt: t0.addingTimeInterval(10)),
                    WorldFactEvent(id: "f_prose_loc", entityID: "c_lin", attribute: FactAttribute.Key.location, value: "港口码头", nodeID: "n1", authority: .canonProseQuote, createdAt: t0.addingTimeInterval(11)),
                ],
                epistemicBeliefs: [
                    EpistemicBelief(id: "b_ai_override", characterID: "c_lin", topic: "师父下落", believedTruth: "已死于魔教伏击", knowsSecret: false, authority: .inferredByAI, updatedAtNodeID: "n1", updatedAt: t0.addingTimeInterval(12)),
                ],
                threadEvents: [
                    ProspectiveThreadEvent(id: "te_once_rearm", threadID: "th_once", kind: .promoteReady, authority: .inferredByAI, nodeID: "n1", createdAt: t0.addingTimeInterval(13)),
                    ProspectiveThreadEvent(id: "te_rec_rearm", threadID: "th_rec", kind: .promoteReady, authority: .canonProseQuote, nodeID: "n1", createdAt: t0.addingTimeInterval(14)),
                ]
            ),
            createdAt: t0.addingTimeInterval(10)
        ))

        let afterAttack = try graph.replay(to: "n1")
        #expect(afterAttack.facts(for: "c_lin").first?.value == "洛阳古塔")
        #expect(afterAttack.beliefs(for: "c_lin").first?.believedTruth == "仍在北境闭关")
        #expect(afterAttack.conflictWarnings.count >= 4)
        #expect(!(afterAttack.entityPages["c_lin"]?.conflictWarnings.isEmpty ?? true))
        #expect(afterAttack.threads["th_once"]?.state == .enacted)
        #expect(afterAttack.threads["th_rec"]?.state == .ready)

        try graph.appendNode(PlotNode(
            id: "n2",
            parentID: "n1",
            delta: PlotNodeDelta(factEvents: [
                WorldFactEvent(id: "f_auth_loc_updated", entityID: "c_lin", attribute: FactAttribute.Key.location, value: "剑阁密室", nodeID: "n2", authority: .authorDirective, createdAt: t0.addingTimeInterval(20)),
            ]),
            createdAt: t0.addingTimeInterval(20)
        ))
        let updatedFact = try graph.replay(to: "n2").facts(for: "c_lin").first
        #expect(updatedFact?.value == "剑阁密室")
        #expect(updatedFact?.supersedesEventID == "f_auth_loc")
    }

    @Test("DeltaExtractor 单步增量抽取、原文引用鉴权与臆断计划丢弃")
    func typedDeltaExtractionGroundingAndSpeculativeDrop() throws {
        let excerpt = "雨夜里，林昭踏进南疆祭坛，握紧了袖中的半枚玄铁印。"
        let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭")
        let thread = ProspectiveThread(
            id: "th_seal",
            goal: "辨认玄铁印来源",
            state: .pending,
            plantedAtNodeID: "root",
            updatedAtNodeID: "root"
        )
        let messages = DeltaExtractor.buildExtractionPayload(
            excerpt: excerpt,
            knownEntities: [lin],
            activeThreads: [thread]
        ).messages
        #expect(messages.count == 2 && messages[0].role == .system)

        let rawResponse = """
        ```json
        {
          "facts": [
            { "entity_id": "c_lin", "attribute": "location", "value": "南疆祭坛", "quote": "林昭踏进南疆祭坛" },
            { "entity_id": "c_lin", "attribute": "goal", "value": "投靠反派", "quote": "这段原文里根本没有的话" }
          ],
          "beliefs": [
            { "character_id": "c_lin", "topic": "印章归属", "believed_truth": "确认印章与南疆相关", "knows_secret": true, "quote": "半枚玄铁印" }
          ],
          "threads": [
            { "thread_id": "th_seal", "action": "ready", "quote": "半枚玄铁印" },
            { "thread_id": "th_fake", "action": "todo", "goal": "下一章再买壶茶" }
          ],
          "todos": ["后续计划偷袭祭坛"],
          "scene_card": "林昭雨夜进入南疆祭坛并确认半枚玄铁印线索"
        }
        ```
        """
        let extracted = try DeltaExtractor.parseDelta(from: rawResponse, excerpt: excerpt, nodeID: "n1")
        #expect(extracted.droppedSpeculativeCount == 2)
        #expect(extracted.ungroundedFactCount == 1)
        #expect(extracted.delta.factEvents.count == 1)
        #expect(extracted.delta.factEvents.first?.authority == .canonProseQuote)

        var state = NarrativeSnapshot(
            atNodeID: "root",
            pathNodeIDs: ["root"],
            entityPages: ["c_lin": lin],
            activeFacts: [
                "c_lin\u{1F}goal": WorldFactEvent(
                    id: "f_goal_auth",
                    entityID: "c_lin",
                    attribute: FactAttribute.Key.goal,
                    value: "守护师门秘密",
                    nodeID: "root",
                    authority: .authorDirective
                )
            ],
            threads: ["th_seal": thread]
        )
        StateReducer.apply(delta: extracted.delta, nodeID: "n1", to: &state)
        #expect(state.facts(for: "c_lin").first(where: { $0.attribute == "location" })?.value == "南疆祭坛")
        #expect(state.facts(for: "c_lin").first(where: { $0.attribute == "goal" })?.value == "守护师门秘密")
        #expect(state.threads["th_seal"]?.state == .ready)
        #expect(state.pyramid.recentSceneCards.count == 1)
    }

    @Test("MemoryAuditor 离线审计 4 类检出与清理节点重放收敛")
    func offlineMemoryAuditAndCleanupConvergence() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_500_000)
        let bloatedEntity = EntityPage(
            id: "c_lin",
            kind: .character,
            name: "林昭",
            summary: String(repeating: "旧档案条目；", count: 90),
            hardBoundaries: ["不伤无辜", "不伤无辜", "不留名号"],
            conflictWarnings: ["冲突告警一", "冲突告警二", "冲突告警三"]
        )
        let oldBelief = EpistemicBelief(
            id: "b_loc",
            characterID: "c_lin",
            topic: "location",
            believedTruth: "码头",
            knowsSecret: true,
            authority: .canonProseQuote,
            updatedAtNodeID: "root",
            quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "林昭仍在码头"),
            updatedAt: t0
        )
        let inferredBelief = EpistemicBelief(
            id: "b_ungrounded",
            characterID: "c_lin",
            topic: "suspicion",
            believedTruth: "怀疑账房失窃",
            knowsSecret: false,
            authority: .inferredByAI,
            updatedAtNodeID: "root",
            quoteAnchor: nil,
            updatedAt: t0
        )
        var graph = StoryGraph.makeInitial(
            rootID: "root",
            initialDelta: PlotNodeDelta(
                entityPageUpserts: [bloatedEntity],
                epistemicBeliefs: [oldBelief, inferredBelief],
                threadEvents: [
                    ProspectiveThreadEvent(
                        threadID: "th_key",
                        kind: .plant,
                        goal: "归还铜匙",
                        activationCue: "入夜会面",
                        intendedHorizonNodeOffset: 1,
                        nodeID: "root",
                        createdAt: t0
                    )
                ]
            ),
            now: t0
        )
        try graph.appendNode(PlotNode(
            id: "n1",
            parentID: "root",
            summary: "转场北门",
            delta: PlotNodeDelta(factEvents: [
                WorldFactEvent(
                    id: "f_loc_gate",
                    entityID: "c_lin",
                    attribute: "location",
                    value: "北门",
                    nodeID: "n1",
                    authority: .canonProseQuote,
                    quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "林昭抵达北门"),
                    createdAt: t0.addingTimeInterval(10)
                )
            ]),
            createdAt: t0.addingTimeInterval(10)
        ))
        try graph.appendNode(PlotNode(id: "n2", parentID: "n1", summary: "城楼夜巡", createdAt: t0.addingTimeInterval(20)))

        var workspace = NarrativeState(storyGraph: graph)
        try workspace.synchronizeMaterializedHead()

        let report = try MemoryAuditor.audit(workspace: workspace, manuscriptPages: ["第一页只写北门城楼雨夜，林昭抵达北门。"])
        let kinds = Set(report.findings.map(\.kind))
        #expect(kinds.contains(.staleBelief))
        #expect(kinds.contains(.entityPageBloat))
        #expect(kinds.contains(.overdueThread))
        #expect(kinds.contains(.ungroundedFact))

        let cleanedCount = try MemoryAuditor.applyCleanup(findings: report.findings, workspace: &workspace)
        #expect(cleanedCount >= 3)

        let cleanedState = try workspace.materializedState()
        let cleanEntity = try #require(cleanedState.entityPages["c_lin"])
        #expect(cleanEntity.summary.count <= 360)
        #expect(cleanEntity.conflictWarnings.count <= 2)
        #expect(cleanEntity.hardBoundaries.count == 2)
        #expect(cleanedState.beliefs(for: "c_lin").first(where: { $0.topic == "location" })?.believedTruth == "北门")
        #expect(cleanedState.threads["th_key"]?.state == .ready)

        let secondKinds = Set(try MemoryAuditor.audit(workspace: workspace, manuscriptPages: ["林昭抵达北门。"]).findings.map(\.kind))
        #expect(!secondKinds.contains(.staleBelief))
        #expect(!secondKinds.contains(.entityPageBloat))
    }

    @Test("锁定实体档案拒绝自动增量覆写并跳过离线膨胀裁切")
    func lockedEntityBlocksOverwriteAndBloatAudit() throws {
        let t0 = Date(timeIntervalSince1970: 1_798_000_000)
        let locked = EntityPage(
            id: "char_lin",
            kind: .character,
            name: "林昭",
            summary: "作者手改定稿：沉稳寡言，绝不轻信外人。",
            enabled: true,
            isLocked: true,
            updatedAt: t0
        )
        var state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"], entityPages: [locked.id: locked])
        StateReducer.apply(
            delta: PlotNodeDelta(entityPageUpserts: [
                EntityPage(id: "char_lin", kind: .character, name: "林昭", summary: "自动抽取的粗糙改写", updatedAt: t0.addingTimeInterval(60)),
            ]),
            nodeID: "n_locked",
            to: &state
        )
        #expect(state.entityPages["char_lin"]?.summary == locked.summary)

        var ws = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "root", now: t0))
        var bloatedLocked = locked
        bloatedLocked.summary = String(repeating: "手写长设定。", count: 90)
        ws.entityPages[bloatedLocked.id] = bloatedLocked
        ws.hasLiveLedgers = true
        let report = try MemoryAuditor.audit(workspace: ws, now: t0)
        #expect(!report.findings.contains { $0.kind == .entityPageBloat && $0.targetID == "char_lin" })
    }

    @Test("StyleDistiller 样章质心置首、多语域覆盖与语域标签解析")
    func styleDistillerExemplarCentroidAndRegister() {
        let outlierOpening = "【异常引子】" + String(
            repeating: "“你确定？”“确定。”“什么时候走？”“现在。”“钥匙带了吗？”“带了。”",
            count: 14
        )
        let descriptiveBlock = String(
            repeating: "深秋的雨丝斜斜掠过青石板街面，檐角铜铃在湿冷的风里微微晃动，远处茶楼的灯笼映出昏黄光晕。",
            count: 12
        )
        let fastActionBlock = String(
            repeating: "刀光一闪。他侧身避开。靴底打滑。肩头撞上石柱。冷汗渗出。门栓断了。",
            count: 16
        )
        let balancedBlock = String(
            repeating: "林昭收起折扇，抬眼望向窗外渐暗的天色。“今夜水闸会提前落锁。”他低声补了一句，指节轻叩桌面。",
            count: 12
        )
        let reflectiveLongBlock = String(
            repeating: "沿着运河堤岸缓慢前行的这段路程总能让他记起多年前那个同样起雾的清晨，彼时码头上尚未竖起新的石碑，渡船在灰白水面上来回摆渡，岸边柳枝垂落水中带起细碎涟漪，仿佛整座城池的时间都在潮气里停滞了一瞬。",
            count: 6
        )
        let manuscript = [
            outlierOpening, balancedBlock, descriptiveBlock, balancedBlock,
            fastActionBlock, balancedBlock, reflectiveLongBlock, balancedBlock,
            descriptiveBlock, balancedBlock,
        ].joined(separator: "\n\n")

        let exemplars = StyleDistiller.selectExemplarPassages(from: manuscript, maxCount: 5)
        let fingerprints = exemplars.map { StyleDistiller.analyzeFingerprint($0) }
        #expect(exemplars.count == 5)
        #expect(Set(exemplars).count == 5)
        #expect(!exemplars[0].contains("【异常引子】"))
        #expect(fingerprints.contains { $0.dialogueRatio <= 0.15 })
        #expect(fingerprints.contains { $0.shortSentenceRatio >= 0.60 })
        #expect(fingerprints.contains { $0.dialogueRatio >= 0.15 && $0.dialogueRatio <= 0.55 })

        let parsed = StyleDistiller.parseRegister(from: "[场景:对白｜节奏:快｜对白:高] 以动作隔开问答")
        #expect(parsed.sceneType == "对白")
        #expect(parsed.tempo == "快")
        #expect(parsed.dialogueDensity == "高")
        #expect(parsed.technique == "以动作隔开问答")

        let structuredJSON = """
        {"items":[{"scene_type":"动作","tempo":"快","dialogue_density":"低","technique":"短句推进交锋"}]}
        """
        let registers = StyleDistiller.parseExemplarRegisters(structuredJSON, count: 1)
        #expect(registers.count == 1)
        #expect(registers[0].displayLabel == "[场景:动作｜节奏:快｜对白:低] 短句推进交锋")
        let roundTripped = StyleDistiller.parseRegister(from: registers[0].displayLabel)
        #expect(roundTripped == registers[0])
    }

    @Test("NarrativeState.hasSameRevision 使用单调代际号判等，realignLedgersToHead 不保留孤儿实体")
    func hasSameRevisionAndSingleTruthReplay() throws {
        var ws1 = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: "root"))
        try ws1.synchronizeMaterializedHead()
        var ws2 = ws1
        #expect(ws2.hasSameRevision(as: ws1))

        // 未推进 revision 时保持 O(1) 同代判定；推进后立即判脏。
        ws2.revision &+= 1
        #expect(!ws2.hasSameRevision(as: ws1))

        // 直接写入活账本、未经 amendHeadLedger 的孤儿实体，重放后应被清除。
        let orphan = EntityPage(id: "e_orphan", kind: .lore, name: "孤儿设定")
        ws2.applyLedgerDelta(PlotNodeDelta(entityPageUpserts: [orphan]), sourceNodeID: "root")
        #expect(ws2.entityPages["e_orphan"] != nil)
        ws2.realignLedgersToHead()
        #expect(ws2.entityPages["e_orphan"] == nil)

        // 经过 amendHeadLedger 的实体在重放后仍保留。
        let canon = EntityPage(id: "e_canon", kind: .lore, name: "正典设定")
        try ws2.amendHeadLedger(PlotNodeDelta(entityPageUpserts: [canon]))
        ws2.realignLedgersToHead()
        #expect(ws2.entityPages["e_canon"] != nil)
    }

    @Test func narrativeTextUtilitiesDeduplicationAndTrimming() {
        let merged = NarrativeText.appendUniqueSentences(
            "林渊站在旧钟楼下。雨水打湿了风衣。",
            "雨水打湿了风衣！他握紧铜钥匙。",
            separator: ""
        )
        #expect(merged == "林渊站在旧钟楼下。雨水打湿了风衣。\n他握紧铜钥匙。")

        let trimmed = NarrativeText.trimToSentenceBoundary(
            "林渊站在旧钟楼下。雨水打湿了风衣。他握紧铜钥匙。",
            maxLength: 18
        )
        #expect(trimmed == "林渊站在旧钟楼下。雨水打湿了风衣。")
    }

    @Test func anchorIndexAdjustForEditWindowedAndUniqueIDs() {
        let entity = EntityPage(id: "e_lin", kind: .character, name: "林渊")
        let prefix = String(repeating: "甲", count: 100)
        let suffix = String(repeating: "乙", count: 100)
        let baseText = "林渊初遇。" + prefix + "林渊转身。" + suffix + "林渊离开。"
        let initial = AnchorExtractor.extract(from: baseText, knownEntities: [entity], pageIndex: 0, baseUTF16Offset: 0)
        var index = AnchorIndex(version: 1, anchors: initial, indexedUTF16Length: (baseText as NSString).length)
        #expect(index.anchors.count >= 3)

        // 传入空 updatedText（窗口外或纯删除回落）时，编辑前后的远端锚点必须保留且长度按 delta 更新。
        let beforeLen = index.indexedUTF16Length
        let beforeCount = index.anchors.count
        let oldLastID = index.anchors.last!.id
        index.adjustForEdit(
            range: NSRange(location: 105, length: 4),
            replacementUTF16Length: 10,
            updatedText: "",
            knownEntities: [entity]
        )
        #expect(index.indexedUTF16Length == beforeLen + 6)
        #expect(index.anchors.count == beforeCount - 1)
        let shifted = index.anchors.last!
        #expect(shifted.id != oldLastID)
        #expect(shifted.id.contains("_\(shifted.span.utf16Start)_"))

        // 窗口模式传入 baseUTF16Offset > 0 时，远端锚点保留且新锚点按全局偏移写入。
        let windowEdit = "乙林渊回头。"
        let windowBase = 105
        index.adjustForEdit(
            range: NSRange(location: windowBase, length: 0),
            replacementUTF16Length: (windowEdit as NSString).length,
            updatedText: windowEdit,
            knownEntities: [entity],
            baseUTF16Offset: windowBase
        )
        #expect(index.anchors.contains { $0.span.utf16Start == 0 && $0.surfaceText == "林渊" })
        #expect(index.anchors.contains { $0.span.utf16Start == windowBase + 1 && $0.surfaceText == "林渊" })

        // 调用方自定义 ID 的下游锚点平移后应保留原 ID，不覆写为自动偏移 ID。
        var customIndex = AnchorIndex(
            version: 1,
            anchors: [
                MechanicalAnchor(
                    id: "custom_after",
                    kind: .location,
                    surfaceText: "松鹤楼",
                    span: TextSpanAnchor.make(utf16Start: 200, utf16Length: 3, quote: "松鹤楼")
                ),
            ],
            indexedUTF16Length: 240
        )
        customIndex.adjustForEdit(
            range: NSRange(location: 50, length: 5),
            replacementUTF16Length: 12,
            updatedText: "",
            knownEntities: []
        )
        #expect(customIndex.anchors.first?.id == "custom_after")
        #expect(customIndex.anchors.first?.span.utf16Start == 207)
    }

    @Test("POVBlindSpotFilter 屏蔽跨实体事实与他人秘密认知")
    func povBlindSpotIsolation() {
        let other = EntityPage(id: "c_other", kind: .character, name: "周策")
        let blindSpot = EpistemicBelief(
            id: "b1",
            characterID: "c_pov",
            topic: "玉佩秘辛",
            believedTruth: "以为只是普通配饰",
            knowsSecret: false,
            updatedAtNodeID: "root"
        )
        let otherFalseBelief = EpistemicBelief(
            id: "b2",
            characterID: "c_other",
            topic: "玉佩秘辛",
            believedTruth: "以为藏在北城",
            knowsSecret: false,
            updatedAtNodeID: "root"
        )
        let crossEntityFact = WorldFactEvent(
            id: "f1",
            entityID: "c_other",
            attribute: "随身物",
            value: "藏有玉佩秘辛的手札",
            nodeID: "root"
        )
        let filter = POVBlindSpotFilter(povCharacterID: "c_pov", blindSpots: [blindSpot])
        #expect(filter.masks(fact: crossEntityFact, page: other))
        #expect(!filter.isBeliefVisible(otherFalseBelief, pageID: "c_other"))
        #expect(filter.isBeliefVisible(blindSpot, pageID: "c_pov"))
    }

    @Test("实体删除级联清理伏笔关联、冲突告警与锚点引用")
    func entityDeletionCleansThreadsWarningsAndAnchors() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let alice = EntityPage(id: "c_alice", kind: .character, name: "林昭", updatedAt: t0)
        let bob = EntityPage(id: "c_bob", kind: .character, name: "沈舟", updatedAt: t0)
        let thread = ProspectiveThreadEvent(
            threadID: "th_letter",
            kind: .plant,
            goal: "转交密信",
            relatedEntityIDs: ["c_alice", "c_bob"],
            nodeID: "root",
            createdAt: t0
        )
        var workspace = NarrativeState(
            storyGraph: StoryGraph.makeInitial(
                rootID: "root",
                initialDelta: PlotNodeDelta(
                    entityPageUpserts: [alice, bob],
                    threadEvents: [thread]
                ),
                now: t0
            ),
            anchorIndex: AnchorIndex(
                version: 1,
                anchors: [
                    MechanicalAnchor(
                        kind: .entityMention,
                        surfaceText: "林昭",
                        canonicalEntityID: "c_alice",
                        span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 2, quote: "林昭")
                    )
                ]
            )
        )
        try workspace.synchronizeMaterializedHead()
        workspace.conflictWarnings.append(
            StateConflictWarning(
                entityID: "c_alice",
                attribute: "location",
                existingEventID: "f1",
                existingAuthority: .canonProseQuote,
                existingValue: "北门",
                rejectedEventID: "f2",
                rejectedAuthority: .inferredByAI,
                rejectedValue: "南门",
                nodeID: "root",
                message: "冲突"
            )
        )

        let deleted = workspace.deleteEntityPage(id: "c_alice")
        #expect(deleted)
        #expect(workspace.entityPages["c_alice"] == nil)
        #expect(workspace.threads["th_letter"]?.relatedEntityIDs == ["c_bob"])
        #expect(workspace.conflictWarnings.isEmpty)
        #expect(workspace.anchorIndex.anchors.first?.canonicalEntityID == nil)
    }

    @Test("实体合并过滤泛称别名且重放/实时归约迁移 POV 与锚点")
    func entityMergeSanitizesAliasesAndMigratesPOV() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_100)
        let source = EntityPage(
            id: "c_old",
            kind: .character,
            name: "黑袍人",
            aliases: ["神秘人"],
            updatedAt: t0
        )
        let target = EntityPage(
            id: "c_new",
            kind: .character,
            name: "沈青",
            aliases: ["阿青"],
            updatedAt: t0
        )
        let merge = EntityMergeDirective(
            sourceID: "c_old",
            targetID: "c_new",
            canonicalName: "沈青",
            extraAliases: ["师父", "黑衣人", "青先生"],
            mergedAt: t0.addingTimeInterval(10)
        )

        var graph = StoryGraph.makeInitial(
            rootID: "root",
            initialDelta: PlotNodeDelta(entityPageUpserts: [source, target]),
            now: t0
        )
        try graph.appendNode(PlotNode(
            id: "n_merge",
            parentID: "root",
            summary: "确认身份",
            delta: PlotNodeDelta(entityMerges: [merge]),
            createdAt: t0.addingTimeInterval(10)
        ))

        var workspace = NarrativeState(
            storyGraph: graph,
            anchorIndex: AnchorIndex(
                version: 1,
                anchors: [
                    MechanicalAnchor(
                        kind: .entityMention,
                        surfaceText: "黑袍人",
                        canonicalEntityID: "c_old",
                        span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 3, quote: "黑袍人")
                    )
                ]
            ),
            activePOVCharacterID: "c_old"
        )
        workspace.realignLedgersToHead()

        #expect(workspace.activePOVCharacterID == "c_new")
        #expect(workspace.anchorIndex.anchors.first?.canonicalEntityID == "c_new")
        let mergedAliases = workspace.entityPages["c_new"]?.aliases ?? []
        #expect(mergedAliases.contains("青先生"))
        #expect(!mergedAliases.contains("师父"))
        #expect(!mergedAliases.contains("黑衣人"))
    }

    @Test("自动增量 upsert 保留已有未锁定实体的 enabled 与 kind")
    func upsertPreservesEnabledAndKind() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_200)
        let existing = EntityPage(
            id: "loc_gate",
            kind: .location,
            name: "北门",
            summary: "旧城北门",
            enabled: false,
            isLocked: false,
            updatedAt: t0
        )
        var snapshot = NarrativeSnapshot(
            atNodeID: "root",
            pathNodeIDs: ["root"],
            entityPages: [existing.id: existing]
        )
        StateReducer.apply(
            delta: PlotNodeDelta(entityPageUpserts: [
                EntityPage(
                    id: "loc_gate",
                    kind: .artifact,
                    name: "北门",
                    summary: "新摘要",
                    enabled: true,
                    updatedAt: t0.addingTimeInterval(5)
                )
            ]),
            nodeID: "n1",
            to: &snapshot
        )
        #expect(snapshot.entityPages["loc_gate"]?.kind == .location)
        #expect(snapshot.entityPages["loc_gate"]?.enabled == false)
        #expect(snapshot.entityPages["loc_gate"]?.summary == "新摘要")
    }

    @Test("FactAttribute 不误改对字开头的普通属性并保留合法关系前缀")
    func factAttributeChineseRelationPrefix() {
        #expect(FactAttribute.canonical("对手实力") == "对手实力")
        #expect(FactAttribute.canonical("对应法则") == "对应法则")
        #expect(FactAttribute.canonical("对外态度") == "对外态度")
        #expect(FactAttribute.canonical("对林昭的态度") == "relation:林昭")
        #expect(FactAttribute.canonical("对林昭的看法") == "relation:林昭")
        #expect(FactAttribute.canonical("对林昭关系") == "relation:林昭")
        #expect(FactAttribute.canonical("对:林昭") == "relation:林昭")
        #expect(FactAttribute.canonical("与林昭关系") == "relation:林昭")
    }

    @Test("MemoryAuditor 支持跨页引用校验与事实过载清理")
    func memoryAuditorCrossPageQuoteAndFactBloatCleanup() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_300)
        let hero = EntityPage(id: "c_hero", kind: .character, name: "林昭", updatedAt: t0)
        let belief = EpistemicBelief(
            id: "b_cross",
            characterID: "c_hero",
            topic: "暗号",
            believedTruth: "敲三下门",
            knowsSecret: false,
            authority: .canonProseQuote,
            updatedAtNodeID: "root",
            quoteAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 8, quote: "午夜敲击三下木门"),
            updatedAt: t0
        )
        let excessFacts = (0..<18).map { index in
            WorldFactEvent(
                id: "f_\(index)",
                entityID: "c_hero",
                attribute: "custom:attr_\(index)",
                value: "值\(index)",
                nodeID: "root",
                authority: index < 2 ? .inferredByAI : .canonProseQuote,
                createdAt: t0.addingTimeInterval(Double(index))
            )
        }
        var workspace = NarrativeState(
            storyGraph: StoryGraph.makeInitial(
                rootID: "root",
                initialDelta: PlotNodeDelta(
                    entityPageUpserts: [hero],
                    factEvents: excessFacts,
                    epistemicBeliefs: [belief]
                ),
                now: t0
            )
        )
        try workspace.synchronizeMaterializedHead()

        let report = try MemoryAuditor.audit(
            workspace: workspace,
            manuscriptPages: ["前文至此午夜敲击", "三下木门后无人应答。"],
            now: t0
        )
        #expect(!report.findings.contains { $0.id.hasPrefix("stale_quote_") })
        let bloatFindings = report.findings.filter { $0.kind == .entityPageBloat }
        #expect(bloatFindings.count == 1)

        let cleaned = try MemoryAuditor.applyCleanup(findings: bloatFindings, workspace: &workspace, now: t0)
        #expect(cleaned == 1)
        let afterReport = try MemoryAuditor.audit(workspace: workspace, manuscriptPages: ["前文至此午夜敲击", "三下木门后无人应答。"], now: t0)
        #expect(!afterReport.findings.contains { $0.kind == .entityPageBloat })
    }

    @Test("StyleDistiller 支持嵌套引号统计")
    func styleDistillerNestedQuotes() {
        let sample = "“他说「好」后走了”"
        // 内层关闭「好」后仍处于外层“…”之内，“后走了”计入对白字符（共 10 个可见字符，6 个对白字符）。
        let ratio = StyleDistiller.dialogueRatio(of: sample)
        #expect(abs(ratio - 0.6) < 0.01)
    }

    @Test("CorpusExtractParser 通过 JSONExtract.decode 直接解码对象与数组")
    func corpusExtractParserDirectDecode() {
        let wrapped = """
        说明文字
        {"entries":[{"title":"雨夜","text":"雨丝斜掠青石板。","category":"景物","tags":["雨","夜"]}]}
        """
        let fromObject = CorpusExtractParser.parseEntries(from: wrapped)
        #expect(fromObject.count == 1)
        #expect(fromObject[0].title == "雨夜")
        #expect(fromObject[0].text == "雨丝斜掠青石板。")

        let array = """
        [{"sentence":"灯火映出檐角。"}]
        """
        let fromArray = CorpusExtractParser.parseEntries(from: array)
        #expect(fromArray.count == 1)
        #expect(fromArray[0].text == "灯火映出檐角。")
    }
}
