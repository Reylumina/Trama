#if DEBUG
import CoreContextKit
import Foundation

extension SelfCheck {

    @MainActor
    static func runNarrativeChecks() {
        // 验证线性剧情时间线顺序、环/重复/断链防护及后代检索。
        check("narrative.storyGraphLinearGuard") {
            let t0 = Date(timeIntervalSince1970: 1_795_000_000)
            var graph = StoryGraph.makeInitial(
                rootID: "root",
                summary: "开篇",
                now: t0
            )
            try graph.appendNode(
                PlotNode(id: "n1", parentID: "root", summary: "入城", createdAt: t0.addingTimeInterval(10))
            )
            try graph.appendNode(
                PlotNode(id: "n2", parentID: "n1", summary: "夜探", createdAt: t0.addingTimeInterval(20))
            )
            let order = try graph.lineage(to: "n2").map(\.id)
            try expect(order == ["root", "n1", "n2"], "线性时间线应从根到目标节点顺序回溯，实际：\(order)")
            try expect(
                graph.descendants(of: "n1").map(\.id) == ["n2"],
                "后代检索应沿 parentID 返回全部下游节点"
            )

            var selfLoopRejected = false
            do {
                try graph.appendNode(PlotNode(id: "loop", parentID: "loop"))
            } catch StoryGraphError.cycleDetected {
                selfLoopRejected = true
            }
            try expect(selfLoopRejected, "自环节点必须被拒绝")

            var duplicateRejected = false
            do {
                try graph.appendNode(PlotNode(id: "n1", parentID: "root"))
            } catch StoryGraphError.duplicateNodeID("n1") {
                duplicateRejected = true
            }
            try expect(duplicateRejected, "重复节点 ID 必须抛出 duplicateNodeID")

            var missingParentRejected = false
            do {
                try graph.appendNode(PlotNode(id: "orphan", parentID: "ghost"))
            } catch StoryGraphError.missingParent {
                missingParentRejected = true
            }
            try expect(missingParentRejected, "缺失父节点必须抛出 missingParent")

            var malformed = graph
            malformed.nodes["root"]?.parentID = "n2"
            var cycleRejected = false
            do {
                _ = try malformed.lineage(to: "n2")
            } catch StoryGraphError.cycleDetected {
                cycleRejected = true
            }
            try expect(cycleRejected, "父链成环时 lineage 必须抛出 cycleDetected")

            return "线性时间线 + 环/重复/断链防护 + 后代检索 ok"
        }

        // 验证线性重放、客观事实与角色认知分离及剪枝后账本重对齐。
        check("narrative.linearReplayAndPruneRealign") {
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
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "雾港旧书店",
                        nodeID: "root",
                        authority: .canonProseQuote,
                        quoteAnchor: TextSpanAnchor.make(
                            utf16Start: 0,
                            utf16Length: 10,
                            quote: "林昭坐在雾港旧书店柜台后"
                        ),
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

            let branchADelta1 = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_loc_a1",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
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
            )
            try graph.appendNode(
                PlotNode(
                    id: "a1",
                    parentID: "root",
                    delta: branchADelta1,
                    createdAt: t0.addingTimeInterval(30)
                )
            )

            let branchADelta2 = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_cond_a2",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.condition,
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
            )
            try graph.appendNode(
                PlotNode(
                    id: "a2",
                    parentID: "a1",
                    delta: branchADelta2,
                    createdAt: t0.addingTimeInterval(60)
                )
            )

            let stateA2 = try graph.replay(to: "a2")
            try expect(
                stateA2.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.location })?.value == "南疆祭坛"
                    && stateA2.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition })?.value == "右肩中箭",
                "节点 A2 应累计位置与伤势状态"
            )
            try expect(
                stateA2.beliefs(for: "c_lin").first?.knowsSecret == true
                    && stateA2.threads["th_seal"]?.state == .enacted,
                "节点 A2 角色认知与伏笔状态未推进"
            )
            let md = stateA2.entityPages["c_lin"]?.renderedMarkdown(
                resolvedFacts: stateA2.facts(for: "c_lin"),
                beliefs: stateA2.beliefs(for: "c_lin")
            ) ?? ""
            try expect(
                md.contains("南疆祭坛") && md.contains("南疆王族失落的调兵符"),
                "实体页 Markdown 渲染应同时包含世界事实与角色认知"
            )

            var workspace = NarrativeState(storyGraph: graph)
            try workspace.synchronizeMaterializedHead()
            try expect(
                workspace.currentState()
                    .facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition })?.value == "右肩中箭",
                "活账本应包含当前头节点的伤势状态"
            )
            let pruned = workspace.storyGraph.pruneSubtree { $0.id == "a2" }
            try expect(
                pruned.count == 1 && workspace.storyGraph.headNodeID == "a1",
                "剪枝子节点应级联删除并把头指针退回最近存活祖先"
            )
            workspace.realignLedgersToHead()
            let realigned = workspace.currentState()
            try expect(
                realigned.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.location })?.value == "南疆祭坛"
                    && realigned.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition }) == nil
                    && realigned.beliefs(for: "c_lin").first?.knowsSecret == true
                    && realigned.threads["th_seal"]?.state == .enacted,
                "剪枝后 realignLedgersToHead 应按剩余时间线重放并移除被剪枝状态"
            )

            let stateRoot = try graph.replay(to: "root")
            try expect(
                stateRoot.facts(for: "c_lin").first?.value == "雾港旧书店"
                    && stateRoot.facts(for: "c_lin")
                    .first(where: { $0.attribute == WorldFactEvent.StandardAttribute.condition }) == nil
                    && stateRoot.beliefs(for: "c_lin").first?.knowsSecret == false
                    && stateRoot.threads["th_seal"]?.state == .pending,
                "根节点原始状态必须随时无损重放"
            )
            return "线性重放 + 事实/认知分离 + 剪枝重对齐 ok"
        }

        // 验证三级权威仲裁优先级与一次性伏笔重入锁止。
        check("narrative.authorityRankProtection") {
            let t0 = Date(timeIntervalSince1970: 1_795_200_000)
            let rootDelta = PlotNodeDelta(
                entityPageUpserts: [EntityPage(id: "c_lin", kind: .character, name: "林昭")],
                factEvents: [
                    WorldFactEvent(
                        id: "f_auth_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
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
                        id: "te_once_p",
                        threadID: "th_once",
                        kind: .plant,
                        goal: "古塔钟声示警",
                        recurrence: .once,
                        relatedEntityIDs: ["c_lin"],
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_once_e",
                        threadID: "th_once",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_p",
                        threadID: "th_rec",
                        kind: .plant,
                        goal: "月圆夜旧疾复发",
                        recurrence: .recurring,
                        relatedEntityIDs: ["c_lin"],
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_e",
                        threadID: "th_rec",
                        kind: .markEnacted,
                        authority: .canonProseQuote,
                        nodeID: "root",
                        createdAt: t0
                    ),
                ]
            )

            var graph = StoryGraph.makeInitial(rootID: "root", initialDelta: rootDelta, now: t0)
            let attackDelta = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_ai_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "街头客栈",
                        nodeID: "n1",
                        authority: .inferredByAI,
                        createdAt: t0.addingTimeInterval(10)
                    ),
                    WorldFactEvent(
                        id: "f_prose_loc",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "港口码头",
                        nodeID: "n1",
                        authority: .canonProseQuote,
                        createdAt: t0.addingTimeInterval(11)
                    ),
                ],
                epistemicBeliefs: [
                    EpistemicBelief(
                        id: "b_ai_override",
                        characterID: "c_lin",
                        topic: "师父下落",
                        believedTruth: "已死于魔教伏击",
                        knowsSecret: false,
                        authority: .inferredByAI,
                        updatedAtNodeID: "n1",
                        updatedAt: t0.addingTimeInterval(12)
                    )
                ],
                threadEvents: [
                    ProspectiveThreadEvent(
                        id: "te_once_rearm",
                        threadID: "th_once",
                        kind: .promoteReady,
                        authority: .inferredByAI,
                        nodeID: "n1",
                        createdAt: t0.addingTimeInterval(13)
                    ),
                    ProspectiveThreadEvent(
                        id: "te_rec_rearm",
                        threadID: "th_rec",
                        kind: .promoteReady,
                        authority: .canonProseQuote,
                        nodeID: "n1",
                        createdAt: t0.addingTimeInterval(14)
                    ),
                ]
            )
            try graph.appendNode(
                PlotNode(id: "n1", parentID: "root", delta: attackDelta, createdAt: t0.addingTimeInterval(10))
            )

            let afterAttack = try graph.replay(to: "n1")
            try expect(
                afterAttack.facts(for: "c_lin").first?.value == "洛阳古塔",
                "低权威推断与常规引用不得覆盖作者手改设定"
            )
            try expect(
                afterAttack.beliefs(for: "c_lin").first?.believedTruth == "仍在北境闭关",
                "低权威推断不得覆盖高权威角色认知"
            )
            try expect(
                afterAttack.conflictWarnings.count >= 4
                    && !(afterAttack.entityPages["c_lin"]?.conflictWarnings.isEmpty ?? true),
                "拦截低权威覆写后应记录温和冲突标警"
            )
            try expect(
                afterAttack.threads["th_once"]?.state == .enacted,
                "一次性伏笔处于 enacted 时应阻止重复激活"
            )
            try expect(
                afterAttack.threads["th_rec"]?.state == .ready,
                "可重复伏笔允许再次回到 ready"
            )

            let authorOverrideDelta = PlotNodeDelta(
                factEvents: [
                    WorldFactEvent(
                        id: "f_auth_loc_updated",
                        entityID: "c_lin",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "剑阁密室",
                        nodeID: "n2",
                        authority: .authorDirective,
                        createdAt: t0.addingTimeInterval(20)
                    )
                ]
            )
            try graph.appendNode(
                PlotNode(
                    id: "n2",
                    parentID: "n1",
                    delta: authorOverrideDelta,
                    createdAt: t0.addingTimeInterval(20)
                )
            )
            let afterAuthor = try graph.replay(to: "n2")
            let updatedFact = afterAuthor.facts(for: "c_lin").first
            try expect(
                updatedFact?.value == "剑阁密室" && updatedFact?.supersedesEventID == "f_auth_loc",
                "同级最高权威修改必须生效并记录 supersedesEventID 替换链"
            )
            return "三级权威仲裁 + 冲突标警 + 一次性伏笔锁止 ok"
        }

        // 验证分文件 AES-256-GCM 加密写盘、单实体孤立更新及密文篡改拦截。
        check("narrative.encryptedStoreRoundTrip") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("narrative-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }

            let files = FileStore(root: root)
            let projectID = "book-enc"
            let t0 = Date(timeIntervalSince1970: 1_795_300_000)

            let e1 = EntityPage(id: "实体/测试:A", kind: .character, name: "林昭", summary: "初版摘要")
            let e2 = EntityPage(id: "loc_tower", kind: .location, name: "洛阳古塔", summary: "九层废塔")
            let delta = PlotNodeDelta(
                entityPageUpserts: [e1, e2],
                factEvents: [
                    WorldFactEvent(
                        id: "f1",
                        entityID: "实体/测试:A",
                        attribute: WorldFactEvent.StandardAttribute.location,
                        value: "洛阳古塔",
                        nodeID: "root",
                        createdAt: t0
                    )
                ]
            )
            let graph = StoryGraph.makeInitial(rootID: "root", initialDelta: delta, now: t0)
            let anchorIndex = AnchorIndex(
                version: 1,
                anchors: [
                    MechanicalAnchor(
                        id: "anc_past",
                        kind: .location,
                        surfaceText: "雾港旧书店",
                        span: TextSpanAnchor.make(utf16Start: 10, utf16Length: 5, quote: "雾港旧书店")
                    ),
                    MechanicalAnchor(
                        id: "anc_future",
                        kind: .location,
                        surfaceText: "未来皇城",
                        span: TextSpanAnchor.make(utf16Start: 120, utf16Length: 4, quote: "未来皇城")
                    ),
                ],
                indexedUTF16Length: 140
            )
            var workspace = NarrativeState(
                storyGraph: graph,
                anchorIndex: anchorIndex,
                reFoldBoundary: ReFoldBoundary(
                    boundaryTurnIndex: 3,
                    stride: 3,
                    foldedStepNotes: [0: "开篇设定完成"]
                ),
                preservedStyle: StyleDistillation(styleTemplate: "短句冷峻")
            )
            try workspace.synchronizeMaterializedHead()

            try files.narrative.saveWorkspace(workspace, projectID: projectID)

            let storeDir = files.narrative.narrativeDirectory(projectID)
            let entityFiles = [
                files.narrative.entityFileURL(entityID: e1.id, projectID: projectID),
                files.narrative.entityFileURL(entityID: e2.id, projectID: projectID),
            ]
            let allEncryptedURLs = [
                storeDir.appendingPathComponent("manifest.json"),
                storeDir.appendingPathComponent("story_graph.json"),
                storeDir.appendingPathComponent("pyramid.json"),
            ] + entityFiles

            for url in allEncryptedURLs {
                let raw = try Data(contentsOf: url)
                try expect(
                    PayloadCipher.isEncrypted(raw),
                    "叙事状态文件必须经过 AES-256-GCM 加密：\(url.lastPathComponent)"
                )
            }

            // 单实体孤立写盘后，确认兄弟实体密文完全未被重写。
            let towerRawBefore = try Data(contentsOf: entityFiles[1])
            var updatedE1 = e1
            updatedE1.summary = "修订后摘要"
            try files.narrative.saveEntityPage(updatedE1, projectID: projectID)
            let towerRawAfter = try Data(contentsOf: entityFiles[1])
            try expect(towerRawBefore == towerRawAfter, "单实体独立更新不得重写兄弟实体文件")
            try expect(
                files.narrative.loadEntityPage(id: e1.id, projectID: projectID)?.summary == "修订后摘要",
                "孤立读取单实体页应返回最新修订"
            )

            try files.narrative.saveEntityPage(e1, projectID: projectID)
            guard case .loaded(let loaded) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                throw StoreStateError.notLoaded
            }
            try expect(loaded.entityPages.count == 2, "实体页往返数量应为 2")
            try expect(loaded.reFoldBoundary.foldedStepNotes[0] == "开篇设定完成", "折叠边界信息丢失")
            try expect(
                loaded.anchorIndex.anchors(beforeUTF16: 50).map(\.id) == ["anc_past"],
                "机械索引查询必须遵循因果偏移截断"
            )
            let loadedState = try loaded.materializedState()
            try expect(
                loadedState.facts(for: e1.id).first?.value == "洛阳古塔",
                "落盘读回后重放剧情图应保持一致"
            )

            // 破坏密文字节时必须明确报损坏，不可静默回退空白工作区。
            var tampered = try Data(contentsOf: entityFiles[0])
            tampered[tampered.count - 1] ^= 0xFF
            try tampered.write(to: entityFiles[0])
            let corruptedState = files.narrative.loadWorkspaceState(projectID: projectID)
            var isCorrupted = false
            if case .corrupted = corruptedState { isCorrupted = true }
            try expect(isCorrupted, "密文损坏时必须返回 .corrupted")

            return "分文件加密 + 孤立实体读写 + 损坏拦截 ok"
        }

        // 验证 JSON 全量存档导入可完整恢复叙事状态与独立实体页。
        check("narrative.archiveImportAndRestore") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("trama-import-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)

            let fullData = try ArchiveFixture.tramaFullBackup()
            let opened = try Archive.openAny(fullData)
            let imported = try Archive.restore(
                opened.projects,
                into: files
            )
            try expect(imported.count == 2, "全量备份样本应导入 2 本书")
            guard case .loaded(let firstWS) = files.narrative.loadWorkspaceState(projectID: ArchiveFixture.firstProjectID) else {
                throw Failure(message: "导入后应能加载首本书的叙事状态")
            }
            let state = try firstWS.materializedState()
            try expect(
                state.entityPages.count == 3,
                "恢复后的叙事状态应保留全部独立档案页"
            )
            try expect(
                state.bookIndexLines(maxLines: 200).count <= 200,
                "目录索引行数不得越界"
            )
            return "JSON 存档叙事恢复 ok"
        }


        runNarrativeCacheAndToolsChecks()
        runNarrativeLedgersAndMemoryChecks()
        runNarrativePersistenceAndEventsChecks()
        runNarrativeSyncAndPruningChecks()
        runNarrativeOrchestratorAndHygieneChecks()
        runNarrativeStyleAndRetrievalChecks()
    }
}
#endif
