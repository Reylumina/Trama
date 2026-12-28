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
        check("narrative.shardedPersistenceAndRevisions") {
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
                try expect(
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
                try expect(!ws2.hasSameRevision(as: ws1), "递增 revision 后必须判定为已变更")
                try files.narrative.saveWorkspace(ws2, previous: ws1, projectID: projectID)

                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let plainGraphData = try PayloadCipher.open(try Data(contentsOf: graphURL))
                let decodedDiskGraph = try decoder.decode(StoryGraph.self, from: plainGraphData)
                try expect(
                    decodedDiskGraph.headNodeID == "n2"
                        && decodedDiskGraph.nodes["n2"]?.parentID == "n1",
                    "剧情时间线变更应直接加密写回 story_graph.json"
                )

                guard case .loaded(let loaded2) = files.narrative.loadWorkspaceState(projectID: projectID) else {
                    throw StoreStateError.notLoaded
                }
                try expect(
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
                try expect(
                    reloadedPruned.storyGraph.headNodeID == "n1"
                        && reloadedPruned.storyGraph.nodes["n2"] == nil,
                    "剪枝删除节点后 story_graph.json 必须反映最新时间线"
                )

                let baseWS = ws3
                try expect(baseWS.hasSameRevision(as: baseWS), "相同 revision 应判定为一致")
                var editedEntityWS = baseWS
                editedEntityWS.entityPages["e_new"] = EntityPage(id: "e_new", kind: .lore, name: "海禁")
                editedEntityWS.revision &+= 1
                try expect(!editedEntityWS.hasSameRevision(as: baseWS), "递增 revision 后必须判定为已变更")

                var wsOrigZero = NarrativeState(
                    storyGraph: StoryGraph.makeInitial(rootID: "r0", summary: "原开篇", now: t0)
                )
                try wsOrigZero.synchronizeMaterializedHead()
                try files.narrative.saveWorkspace(wsOrigZero, previous: nil, projectID: "shard_replace")
                var wsReplacedZero = wsOrigZero
                wsReplacedZero.storyGraph = StoryGraph.makeInitial(rootID: "r0", summary: "重置新开篇", now: t0)
                wsReplacedZero.revision &+= 1
                try expect(!wsReplacedZero.hasSameRevision(as: wsOrigZero), "整图替换递增 revision 后必须判定为已变更")
                try files.narrative.saveWorkspace(wsReplacedZero, previous: wsOrigZero, projectID: "shard_replace")
                if case .loaded(let reloadedReplaced) = files.narrative.loadWorkspaceState(projectID: "shard_replace") {
                    try expect(
                        reloadedReplaced.storyGraph.nodes["r0"]?.summary == "重置新开篇",
                        "整图替换后必须真实覆盖落盘"
                    )
                } else {
                    throw StoreStateError.notLoaded
                }

                return "分片加密落盘 + 时间线直写 + 剪枝同步 + 整图替换与 revision 判等 ok"
            }
        }

        // 验证四类实体分化（人物/地点/物件/世界观）、常驻世界观进 Tier 0、触发词唤醒及世界同步模型设置往返。
        check("narrative.entityOntologyAndWorldSyncSettings") {
            let roundTripPage = EntityPage(
                id: "lore_roundtrip",
                kind: .lore,
                name: "灵气潮汐",
                triggerKeywords: ["灵气"],
                activationMode: .always,
                summary: "满月时灵气暴涨",
                identity: "灵力体系"
            )
            let decodedPage = try JSONDecoder().decode(
                EntityPage.self,
                from: try JSONEncoder().encode(roundTripPage)
            )
            try expect(
                decodedPage == roundTripPage,
                "EntityPage 应支持 Codable 往返"
            )

            let alwaysLore = EntityPage(
                id: "lore_always",
                kind: .lore,
                name: "灵力反噬铁律",
                activationMode: .always,
                summary: "越阶强行催动秘术必损经脉",
                identity: "修炼法则",
                hardBoundaries: ["筑基期不可承受元婴灵压"]
            )
            let triggeredLore = EntityPage(
                id: "lore_keyword",
                kind: .lore,
                name: "天机阁密律",
                triggerKeywords: ["星盘", "问卜"],
                activationMode: .mentioned,
                summary: "卜算天机须折寿三年",
                identity: "宗门制度",
                hardBoundaries: ["不得向外人泄露卦象代价"]
            )
            let hero = EntityPage(
                id: "c_hero",
                kind: .character,
                name: "林昭",
                summary: "性格谨慎",
                identity: "北境斥候",
                voiceProfile: "短句寡言",
                hardBoundaries: ["绝不背弃同袍"]
            )
            let inn = EntityPage(
                id: "l_inn",
                kind: .location,
                name: "松鹤楼",
                summary: "临街两层木楼，二楼雅间直通后巷屋檐",
                identity: "城南茶楼",
                voiceProfile: "不应出现在地点渲染中的残留声线",
                hardBoundaries: ["后门子时落锁"]
            )
            let relic = EntityPage(
                id: "a_relic",
                kind: .artifact,
                name: "玄铁星盘",
                triggerKeywords: ["推演"],
                summary: "掌心大小的乌铁圆盘，盘面刻二十八宿",
                identity: "林昭贴身持有",
                hardBoundaries: ["每日至多催动一次"]
            )

            var state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"])
            for page in [alwaysLore, triggeredLore, hero, inn, relic] {
                state.entityPages[page.id] = page
            }
            state.epistemicBeliefs["b_inn_leak"] = EpistemicBelief(
                id: "b_inn_leak",
                characterID: "l_inn",
                topic: "误挂给地点的认知",
                believedTruth: "不应出现",
                knowsSecret: true,
                updatedAtNodeID: "root"
            )

            let frozen = ContextOrchestrator.buildFrozenSystemPrefix(
                globalPreset: "",
                aiFlavorRules: "",
                skills: [],
                universes: [],
                preservedStyle: StyleDistillation(),
                alwaysOnLorePages: [alwaysLore, hero]
            )
            try expect(
                frozen.contains("【常驻世界观】")
                    && frozen.contains("灵力反噬铁律")
                    && frozen.contains("筑基期不可承受元婴灵压")
                    && !frozen.contains("林昭"),
                "Tier 0 静态前缀应仅纳入启用的常驻世界观，不应混入人物"
            )

            let cone = ContextOrchestrator.buildQueryConeBlock(
                state: state,
                scanText: "林昭推开松鹤楼后窗，指尖在玄铁星盘边缘一按，借星盘推演今夜祸福。",
                povCharacterID: "c_hero"
            )
            try expect(
                cone.block.contains("【当前在场人物与认知边界】")
                    && cone.block.contains("【当前地点】")
                    && cone.block.contains("【当前物件】")
                    && cone.block.contains("【相关世界观】")
                    && cone.block.contains("天机阁密律")
                    && !cone.block.contains("灵力反噬铁律")
                    && !cone.block.contains("不应出现在地点渲染中的残留声线")
                    && !cone.block.contains("误挂给地点的认知"),
                "Tier 2 应按四类分块渲染、支持触发词带入词条、去重常驻世界观，并隔离非人物的声线与认知"
            )

            let extractorJSON = #"{"entities":[{"id":"","kind":"世界观","name":"血契反噬","trigger_keywords":["血誓","契印"],"activation_mode":"always","identity":"禁术体系","summary":"背誓者心脉俱断"}]}"#
            let parsedEntities = try EntityExtractor.parseEntities(from: extractorJSON, existingPages: [])
            try expect(
                parsedEntities.upserts.first?.kind == .lore
                    && parsedEntities.upserts.first?.activationMode == .always
                    && parsedEntities.upserts.first?.triggerKeywords == ["血誓", "契印"],
                "实体解析器应正确识别世界观分类、激活方式与触发关键词"
            )

            var settings = AppSettings(narrativeSyncProviderID: "sync_flash_provider")
            let encodedSettings = try JSONEncoder().encode(settings)
            let decodedSettings = try JSONDecoder().decode(AppSettings.self, from: encodedSettings)
            try expect(
                decodedSettings.narrativeSyncProviderID == "sync_flash_provider",
                "AppSettings.narrativeSyncProviderID 应支持 Codable 往返"
            )

            settings.providers = [
                ProviderSetting(id: "p_writer", kind: .openAICompatible, model: "writer-pro"),
                ProviderSetting(id: "p_sync", kind: .openAICompatible, model: "sync-flash"),
            ]
            settings.activeProviderID = "p_writer"
            settings.narrativeSyncProviderID = "p_sync"
            let resolvedSyncID = settings.providers.first(where: { $0.id == settings.narrativeSyncProviderID })?.id
            try expect(resolvedSyncID == "p_sync", "独立世界更新服务商设置应准确解析到指定供应方")

            let mdSample = """
            # 标题
            ---
            > 第一行引用
            > 第二行引用
            - 无序条目
            1. 第一项
            2. 第二项
            ```
            let x = 1
            ```
            普通正文段落。
            """
            let mdBlocks = MarkdownDocumentView.parseBlocks(from: mdSample)
            try expect(
                mdBlocks.count == 8
                    && {
                        if case .heading(0, 1, let c) = mdBlocks[0] { return String(c.characters) == "标题" }
                        return false
                    }()
                    && mdBlocks[1] == .divider(id: 1)
                    && {
                        if case .quote(2, let ps) = mdBlocks[2] {
                            return ps.map { String($0.characters) }.joined(separator: "\n").contains("第一行引用")
                        }
                        return false
                    }()
                    && {
                        if case .bullet(3, let c) = mdBlocks[3] { return String(c.characters) == "无序条目" }
                        return false
                    }()
                    && {
                        if case .numbered(4, "1.", let c) = mdBlocks[4] { return String(c.characters) == "第一项" }
                        return false
                    }()
                    && {
                        if case .numbered(5, "2.", let c) = mdBlocks[5] { return String(c.characters) == "第二项" }
                        return false
                    }()
                    && mdBlocks[6] == .codeBlock(id: 6, code: "let x = 1")
                    && {
                        if case .paragraph(7, let c) = mdBlocks[7] { return String(c.characters) == "普通正文段落。" }
                        return false
                    }(),
                "MarkdownDocumentView.parseBlocks 应完整识别标题、分隔线、引用块、代码块、无序与有序列表及段落"
            )

            return "四类档案分化 + 常驻世界观 + 触发词带入 + 世界更新模型设置 ok"
        }

        // 验证冷同步抽取拦截无依据认知臆测、保留多目标关系与结构化事件。
        check("narrative.episodicExtractionAndSpeculativeFilter") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            let rootID = "root"
            let initDelta = PlotNodeDelta(
                entityPageUpserts: [
                    EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                    EntityPage(id: "c_shen", kind: .character, name: "沈清秋", identity: "南城掌柜"),
                    EntityPage(id: "c_zhao", kind: .character, name: "赵二", identity: "漕帮暗桩"),
                ],
                factEvents: [
                    WorldFactEvent(entityID: "c_lin", attribute: "relation:沈清秋", value: "表面恭敬，实则防备", nodeID: rootID, createdAt: t0),
                    WorldFactEvent(entityID: "c_lin", attribute: "relation:赵二", value: "暗中互通消息", nodeID: rootID, createdAt: t0),
                ]
            )
            let initialWorkspace = NarrativeState(
                storyGraph: StoryGraph.makeInitial(rootID: rootID, initialDelta: initDelta, now: t0)
            )
            let importedState = try initialWorkspace.materializedState()

            let excerpt = "沈清秋在松鹤楼低声拆穿了假信，林昭这才明白旧案另有主谋。"
            let deltaJSON = """
            {
              "facts": [
                {"entity_id":"c_lin","attribute":"relation:沈清秋","value":"已识破沈清秋暗中查案","quote":"沈清秋在松鹤楼低声拆穿了假信"}
              ],
              "beliefs": [
                {"character_id":"c_lin","topic":"常规猜测","believed_truth":"猜测对方想喝茶","knows_secret":false,"quote":""},
                {"character_id":"c_lin","topic":"旧案主谋","believed_truth":"意识到另有主谋","knows_secret":true,"quote":"旧案另有主谋"}
              ],
              "events": [
                {"id":"","title":"松鹤楼拆信","arc":"南疆追查线","scene":"松鹤楼","participants":["林昭","沈清秋"],"cause":"假信引蛇出洞","development":"当面对质","outcome":"识破主谋线索","status":"resolved","quote":"沈清秋在松鹤楼低声拆穿了假信"}
              ],
              "threads": []
            }
            """
            let parsed = try DeltaExtractor.parseDelta(
                from: deltaJSON,
                excerpt: excerpt,
                nodeID: "n1",
                knownEntities: Array(importedState.entityPages.values),
                now: t0.addingTimeInterval(20)
            )
            try expect(
                parsed.droppedSpeculativeCount >= 1
                    && parsed.delta.epistemicBeliefs.count == 1
                    && parsed.delta.epistemicBeliefs.first?.authority == .canonProseQuote
                    && parsed.delta.episodicEvents.count == 1
                    && parsed.delta.episodicEvents.first?.status == .resolved
                    && parsed.delta.factEvents.first?.attribute == "relation:沈清秋",
                "冷同步抽取应拦截无依据认知臆测、保留多目标关系与结构化事件"
            )
            return "冷同步事件抽取与臆测过滤 ok"
        }

        // 验证事件与多目标关系在一跳召回、伏笔场景相关性门控及词法预检时序规则。
        check("narrative.sceneGatedThreadsAndOneHopRecall") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            let rootID = "root"
            let initDelta = PlotNodeDelta(
                entityPageUpserts: [
                    EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "旧书店店主"),
                    EntityPage(id: "c_shen", kind: .character, name: "沈清秋", identity: "南城掌柜"),
                    EntityPage(id: "c_zhao", kind: .character, name: "赵二", identity: "漕帮暗桩"),
                ],
                factEvents: [
                    WorldFactEvent(entityID: "c_lin", attribute: "relation:沈清秋", value: "表面恭敬，实则防备", nodeID: rootID, createdAt: t0),
                    WorldFactEvent(entityID: "c_lin", attribute: "relation:赵二", value: "暗中互通消息", nodeID: rootID, createdAt: t0),
                ],
                episodicEvents: [
                    EpisodicEvent(
                        id: "ev_dock",
                        title: "雾港码头密会",
                        scene: "雾港老码头",
                        participantEntityIDs: ["c_lin", "c_shen"],
                        cause: "匿名信约见",
                        development: "双方交换半枚玄铁令",
                        status: .ongoing,
                        nodeID: rootID,
                        updatedAt: t0
                    )
                ]
            )
            var ws = NarrativeState(
                storyGraph: StoryGraph.makeInitial(rootID: rootID, initialDelta: initDelta, now: t0)
            )
            ws.applyLedgerDelta(
                PlotNodeDelta(
                    factEvents: [
                        WorldFactEvent(
                            id: "f_zhao_only_attr",
                            entityID: "c_lin",
                            attribute: "relation:赵二",
                            value: "可随时联络的暗线",
                            nodeID: "root",
                            authority: .canonProseQuote,
                            createdAt: t0.addingTimeInterval(5)
                        )
                    ],
                    threadEvents: [
                        ProspectiveThreadEvent(
                            id: "p_rel_ready",
                            threadID: "th_dock_ready",
                            kind: .plant,
                            goal: "林昭交付老码头暗格钥匙",
                            activationCue: "老码头交接",
                            relatedEntityIDs: ["c_lin"],
                            nodeID: "root",
                            createdAt: t0
                        ),
                        ProspectiveThreadEvent(
                            id: "r_rel_ready",
                            threadID: "th_dock_ready",
                            kind: .promoteReady,
                            nodeID: "root",
                            createdAt: t0.addingTimeInterval(1)
                        ),
                        ProspectiveThreadEvent(
                            id: "p_unrel_1",
                            threadID: "th_unrel_1",
                            kind: .plant,
                            goal: "无关伏笔甲",
                            relatedEntityIDs: ["c_shen"],
                            nodeID: "root",
                            createdAt: t0
                        ),
                        ProspectiveThreadEvent(
                            id: "r_unrel_1",
                            threadID: "th_unrel_1",
                            kind: .promoteReady,
                            nodeID: "root",
                            createdAt: t0.addingTimeInterval(1)
                        ),
                        ProspectiveThreadEvent(
                            id: "p_unrel_2",
                            threadID: "th_unrel_2",
                            kind: .plant,
                            goal: "无关伏笔乙",
                            relatedEntityIDs: ["c_shen"],
                            nodeID: "root",
                            createdAt: t0
                        ),
                        ProspectiveThreadEvent(
                            id: "r_unrel_2",
                            threadID: "th_unrel_2",
                            kind: .promoteReady,
                            nodeID: "root",
                            createdAt: t0.addingTimeInterval(1)
                        ),
                        ProspectiveThreadEvent(
                            id: "p_pend_hit",
                            threadID: "th_pend_hit",
                            kind: .plant,
                            goal: "暗夜钟声响起后验证暗号",
                            activationCue: "暗夜钟声",
                            relatedEntityIDs: [],
                            evidenceAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "巷口铜钟三响"),
                            nodeID: "root",
                            createdAt: t0
                        ),
                        ProspectiveThreadEvent(
                            id: "p_pend_entity_only",
                            threadID: "th_pend_entity_only",
                            kind: .plant,
                            goal: "血月升起后揭开血契",
                            activationCue: "血月升起",
                            relatedEntityIDs: ["c_lin"],
                            nodeID: "root",
                            createdAt: t0
                        ),
                    ]
                ),
                sourceNodeID: "root"
            )
            let stateForCone = ws.currentState()
            let cone = ContextOrchestrator.buildQueryConeBlock(
                state: stateForCone,
                scanText: "林昭独自走在雨巷中，听见远处传来暗夜钟声。"
            )
            try expect(
                cone.block.contains("【相关关键事件】")
                    && cone.block.contains("雾港码头密会")
                    && cone.block.contains("【关联离场实体（一跳）】")
                    && cone.block.contains("赵二")
                    && cone.block.contains("林昭交付老码头暗格钥匙")
                    && !cone.block.contains("无关伏笔甲")
                    && cone.block.contains("【当前场景关联潜伏伏笔")
                    && cone.block.contains("暗夜钟声响起后验证暗号")
                    && cone.block.contains("巷口铜钟三响")
                    && !cone.block.contains("th_pend_entity_only")
                    && !cone.block.contains("参考"),
                "热路径应注入相关关键事件、通过 relation:赵二 触发一跳召回，并对伏笔做线索词门控与原文依据透出"
            )

            let extractionMessages = DeltaExtractor.buildExtractionPayload(
                excerpt: "巷口铜钟再响，林昭轻声对出了暗号。",
                knownEntities: [],
                activeThreads: Array(stateForCone.threads.values),
                activeEvents: []
            ).messages
            let extractionText = extractionMessages.map(\.content).joined(separator: "\n")
            try expect(
                extractionText.contains("暗夜钟声")
                    && extractionText.contains("巷口铜钟三响")
                    && extractionText.contains("satisfied"),
                "冷同步伏笔提示词应包含激活线索、埋设原文依据与 once 兑现提示"
            )

            ws.anchorIndex = AnchorIndex(
                version: 1,
                anchors: [
                    MechanicalAnchor(
                        id: "anc_clock",
                        kind: .artifactOrCount,
                        surfaceText: "铜钟",
                        span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "巷口铜钟三响")
                    )
                ],
                indexedUTF16Length: 120
            )
            var checkSettings = AppSettings()
            checkSettings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            checkSettings.activeProviderID = checkSettings.providers[0].id
            let composedWithPrefetch = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: "第一章 雾港旧事：巷口铜钟三响。\n\n第五章 雨巷：林昭听见远处传来暗夜钟声。",
                history: [],
                userInstruction: "林昭留意铜钟动静",
                settings: checkSettings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 30,
                inputBudget: 16_000,
                enableTools: false
            )
            let prefetchJoined = composedWithPrefetch.messages.map(\.content).joined(separator: "\n")
            try expect(
                prefetchJoined.contains(ContextOrchestrator.lexicalPrefetchPrecedenceRule),
                "词法预检片段应附带状态时序优先级规则以防状态漂移"
            )
            return "场景门控伏笔 + 一跳关系召回 + 预检时序规则 ok"
        }

        // 验证关键事件持久化往返及过时认知冲突审计保留角色信息差盲区。
        check("narrative.episodicPersistenceAndStaleBeliefAudit") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            let decodedEmptyDelta = try JSONDecoder().decode(
                PlotNodeDelta.self,
                from: try JSONEncoder().encode(PlotNodeDelta())
            )
            try expect(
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
            try expect(
                WorldAuditTools.canSyncLatestFact(for: staleFinding, workspace: auditWS),
                "attribute 与 topic 非完全同名时也应检出 staleBelief 并支持同步最新事实"
            )
            let syncedCount = try MemoryAuditor.applyCleanup(
                findings: [staleFinding],
                workspace: &auditWS
            )
            try expect(
                syncedCount == 1
                    && auditWS.currentState().beliefs(for: "c_lin").first(where: { $0.id == "b_shen_stance" })?.believedTruth == "沈清秋已识破伪装"
                    && auditWS.currentState().beliefs(for: "c_lin").first(where: { $0.id == "b_shen_blindspot" })?.believedTruth == "误以为沈清秋仍不知情",
                "同步清理应只更新已知情角色的过时认知，严禁抹平 knowsSecret=false 的角色信息差盲区"
            )

            return try SelfCheckRunner.withTempDirectory("episodic-check") { tempRoot in
                let files = FileStore(root: tempRoot)
                try files.narrative.saveWorkspace(auditWS, projectID: "ep_store")
                if case .loaded(let reloaded) = files.narrative.loadWorkspaceState(projectID: "ep_store") {
                    try expect(reloaded.episodicEvents["evt_branch_a"]?.title == "A线暗杀危机", "关键事件必须经加密 ledgers.json 往返持久化")
                } else {
                    throw StoreStateError.notLoaded
                }

                return "关键事件持久化 + 认知冲突审计保留盲区 ok"
            }
        }

        // 验证旧档回流隔离、ReFold 无工具提示与撤回边界清理、语境改写与局部锚点调整。
        check("narrative.conflictFixesAndContextRewrite") {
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
                try expect(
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
                try expect(
                    !noToolJoined.contains("restore_turn") && noToolPlan.foldedTurnCount > 0,
                    "禁用工具时 ReFold 存根不得出现 restore_turn 工具提示"
                )

                _ = session.conversation.withdraw(from: "m2")
                let invalidatedBoundary = session.narrative.ensureState().reFoldBoundary
                try expect(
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
                    settings: AppSettings(globalPreset: "保持克制冷峻")
                )
                let rewriteJoined = rewriteMessages.map(\.content).joined(separator: "\n")
                try expect(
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
                try expect(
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
