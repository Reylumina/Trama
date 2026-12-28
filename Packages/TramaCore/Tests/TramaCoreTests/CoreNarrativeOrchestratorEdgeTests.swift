import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Testing

@Suite("CoreNarrativeKit 注意力布局、账本约束与检索门控", .tags(.narrative, .context))
struct CoreNarrativeOrchestratorEdgeTests {

    @Test("消费端注意力排布、语义去噪、重复抑制与超长档案摘要预算")
    func orchestratorAttentionLayoutAndDedupe() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_960_000)
        let longSummary = "核心性格冷静克制，极擅察言观色。" + String(repeating: "曾在江南旧案中孤身潜伏数月不露破绽。", count: 14) + "此刻正屏息躲在茶楼暗格后。"
        let lin = EntityPage(
            id: "auto_character_deadbeef",
            kind: .character,
            name: "林昭",
            summary: longSummary,
            identity: "旧书店掌柜",
            voiceProfile: "短句寡言",
            updatedAt: t0
        )
        let shen = EntityPage(
            id: "auto_character_cafe0001",
            kind: .character,
            name: "沈清秋",
            summary: "城府极深，擅借刀杀人",
            identity: "南疆密使",
            updatedAt: t0
        )
        let p0 = "第一章：林昭在老码头青石阶下压着半截铜钥匙。\n"
        let p1 = String(repeating: "雨夜街巷冷清无人。\n", count: 8)
            + "茶室内灯影摇曳，林昭盯着沈清秋手中的密信，指尖缓缓按住桌沿。"
        let fullManuscript = p0 + "\n\n" + p1

        var ws = NarrativeState(
            preservedStyle: StyleDistillation(
                exemplars: [
                    CorpusEntry(
                        id: "ex_teahouse",
                        source: "样本",
                        title: "[场景:动作｜节奏:快｜对白:低] 茶室对峙拆穿假印鉴动作示范",
                        text: "灯花啪地一爆，茶盏盖子刮过瓷沿，发出极轻的一声脆响。"
                    )
                ]
            )
        )
        ws.storyGraph = StoryGraph.makeInitial(rootID: "root", summary: "开篇码头伏笔", now: t0)
        try ws.storyGraph.appendNode(
            PlotNode(
                id: "sync_1",
                parentID: "root",
                summary: "林昭茶楼试探沈清秋",
                manuscriptAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 10, quote: "第一章"),
                createdAt: t0.addingTimeInterval(10)
            )
        )
        try ws.storyGraph.appendNode(
            PlotNode(
                id: "plan_next",
                parentID: "sync_1",
                summary: "当场拆穿密信上的假印鉴",
                createdAt: t0.addingTimeInterval(20)
            )
        )
        ws.applyLedgerDelta(
            PlotNodeDelta(
                entityPageUpserts: [lin, shen],
                factEvents: [
                    WorldFactEvent(
                        entityID: lin.id,
                        attribute: "location",
                        value: "茶室",
                        nodeID: "sync_1",
                        authority: .canonProseQuote,
                        createdAt: t0
                    ),
                    WorldFactEvent(
                        entityID: lin.id,
                        attribute: "relation:沈清秋",
                        value: "高度警惕",
                        nodeID: "sync_1",
                        authority: .canonProseQuote,
                        createdAt: t0
                    ),
                ],
                pyramidPatch: NarrativePyramidPatch(addedRecentSceneCards: ["林昭茶楼试探沈清秋"])
            ),
            sourceNodeID: "sync_1"
        )

        var bm25 = ManuscriptIndex.IncrementalBM25Index()
        _ = bm25.updatePage(index: 0, text: p0, utf16Start: 0)
        _ = bm25.updatePage(index: 1, text: p1, utf16Start: (p0 as NSString).length + 2)

        let config = NarrativePromptConfig(corpusEnabled: true)
        let instruction = "请紧接写林昭拆穿密信假印鉴的动作"
        let noToolsPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: fullManuscript,
            history: [],
            userInstruction: instruction,
            config: config,
            enabledUniverseEntryIDs: [],
            tailCodePointLimitOverride: 80,
            inputBudget: 16_000,
            enableTools: false,
            bm25Index: bm25
        )
        let noToolsMerged = noToolsPrompt.messages.map(\.content).joined(separator: "\n")
        let idxPrefetch = noToolsMerged.range(of: "老码头青石阶下压着半截铜钥匙")?.lowerBound
        let idxStyle = noToolsMerged.range(of: "灯花啪地一爆")?.lowerBound
        let idxBody = noToolsMerged.range(of: "【当前场次正文】")?.lowerBound
        let idxBeat = noToolsMerged.range(of: "【本幕待写目标】")?.lowerBound
        let idxInstr = noToolsMerged.range(of: instruction)?.lowerBound
        let sceneCardCount = noToolsMerged.components(separatedBy: "林昭茶楼试探沈清秋").count - 1

        #expect(!noToolsMerged.contains("【全书实体与伏笔索引目录"))
        #expect(!noToolsMerged.contains(lin.id))
        #expect(!noToolsMerged.contains("location="))
        #expect(noToolsMerged.contains("位置：茶室"))
        #expect(noToolsMerged.contains("与沈清秋关系：高度警惕"))
        #expect(sceneCardCount == 1)
        #expect(!noToolsMerged.contains("性格与背景：\(longSummary)"))
        #expect(noToolsMerged.contains("核心性格冷静克制"))
        #expect(noToolsMerged.contains("屏息躲在茶楼暗格后"))
        if let idxPrefetch, let idxStyle, let idxBody, let idxBeat, let idxInstr {
            #expect(idxPrefetch < idxStyle)
            #expect(idxStyle < idxBody)
            #expect(idxBody < idxBeat)
            #expect(idxBeat < idxInstr)
        } else {
            Issue.record("缺少预期段落标记")
        }

        let withToolsPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: fullManuscript,
            history: [],
            userInstruction: instruction,
            config: config,
            enabledUniverseEntryIDs: [],
            tailCodePointLimitOverride: 80,
            inputBudget: 16_000,
            enableTools: true,
            bm25Index: bm25
        )
        let withToolsMerged = withToolsPrompt.messages.map(\.content).joined(separator: "\n")
        #expect(withToolsMerged.contains("【全书实体与伏笔索引目录") && withToolsMerged.contains(lin.id))
    }

    @Test("属性同义归一、时间线覆写、瞬时动作拦截与脏事实撤回")
    func factCanonicalizationAndRetraction() {
        let t0 = Date(timeIntervalSince1970: 1_796_500_000)
        #expect(FactAttribute.canonical("当前位置") == "location")
        #expect(FactAttribute.canonical("所在") == "location")
        #expect(FactAttribute.canonical("短期目标") == "goal")
        #expect(FactAttribute.canonical("眼下状态") == "status")
        #expect(FactAttribute.canonical("对沈清秋的态度") == "relation:沈清秋")
        #expect(FactAttribute.canonical("对:沈清秋") == "relation:沈清秋")
        #expect(FactAttribute.canonical("与沈清秋关系") == "relation:沈清秋")
        #expect(FactAttribute.canonical("对手实力") == "对手实力")
        #expect(FactAttribute.canonical("归属") == FactAttribute.Key.owner)
        #expect(FactAttribute.canonical("行动") == nil)
        #expect(FactAttribute.canonical("action") == nil)

        let lin = EntityPage(
            id: "c_lin",
            kind: .character,
            name: "林昭",
            summary: "外冷内热，谨慎克制",
            identity: "巡夜捕快",
            voiceProfile: "言简意赅，较少寒暄",
            hardBoundaries: ["绝不背叛师门"],
            updatedAt: t0
        )
        var state = NarrativeSnapshot(atNodeID: "n2", pathNodeIDs: ["root", "n1", "n2"], entityPages: [lin.id: lin])
        StateReducer.apply(
            delta: PlotNodeDelta(factEvents: [
                WorldFactEvent(id: "f_loc_1", entityID: lin.id, attribute: "当前位置", value: "老码头", nodeID: "n1", createdAt: t0)
            ]),
            nodeID: "n1",
            to: &state
        )
        StateReducer.apply(
            delta: PlotNodeDelta(factEvents: [
                WorldFactEvent(id: "f_loc_2", entityID: lin.id, attribute: "location", value: "城西茶室", nodeID: "n2", createdAt: t0.addingTimeInterval(10)),
                WorldFactEvent(id: "f_action_bad", entityID: lin.id, attribute: "当前行动", value: "伸手端起茶杯抿了一口", nodeID: "n2", createdAt: t0.addingTimeInterval(10)),
            ]),
            nodeID: "n2",
            to: &state
        )
        let facts = state.facts(for: lin.id)
        #expect(facts.count == 1 && facts.first?.attribute == "location" && facts.first?.value == "城西茶室")

        let priorActionFact = WorldFactEvent(
            id: "f_prior_action",
            entityID: lin.id,
            attribute: "行动",
            value: "推门入室",
            nodeID: "n_prior",
            authority: .canonProseQuote,
            createdAt: t0
        )
        var priorState = NarrativeSnapshot(
            atNodeID: "n_prior",
            pathNodeIDs: ["root", "n_prior"],
            entityPages: [lin.id: lin],
            activeFacts: [priorActionFact.slotKey: priorActionFact]
        )
        StateReducer.apply(
            delta: PlotNodeDelta(factEvents: [
                WorldFactEvent(
                    id: "f_prior_retract",
                    entityID: lin.id,
                    attribute: "行动",
                    value: "推门入室",
                    nodeID: "n_prior_clean",
                    authority: .canonProseQuote,
                    supersedesEventID: priorActionFact.id,
                    isRetracted: true,
                    createdAt: t0.addingTimeInterval(5)
                )
            ]),
            nodeID: "n_prior_clean",
            to: &priorState
        )
        #expect(priorState.facts(for: lin.id).isEmpty)
    }

    @Test("changed 门控、快照替换去重、negated_fact_ids 撤回与终态防叠加整理")
    func worldUpdateChangedGateAndConsolidation() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_500_000)
        let lin = EntityPage(
            id: "c_lin",
            kind: .character,
            name: "林昭",
            summary: "外冷内热，谨慎克制",
            identity: "巡夜捕快",
            voiceProfile: "言简意赅，较少寒暄",
            hardBoundaries: ["绝不背叛师门"],
            updatedAt: t0
        )
        let shen = EntityPage(
            id: "c_shen",
            kind: .character,
            name: "沈清秋",
            summary: "城府较深，说话留三分余地",
            identity: "茶室掌柜",
            updatedAt: t0.addingTimeInterval(5)
        )
        let locFact = WorldFactEvent(id: "f_loc_2", entityID: lin.id, attribute: "location", value: "城西茶室", nodeID: "n2", createdAt: t0.addingTimeInterval(10))
        let goalFact = WorldFactEvent(id: "f_goal_1", entityID: lin.id, attribute: "goal", value: "去老码头查铜牌", nodeID: "n1", createdAt: t0)
        let factsByEntity = [lin.id: [locFact, goalFact]]

        let extractPayload = EntityExtractor.buildExtractionPayload(
            manuscriptTail: "茶室内灯影摇曳，林昭放下了查铜牌的念头，只静静听沈清秋说话。",
            existingPages: [lin, shen],
            existingFactsByEntity: factsByEntity,
            includeFacts: true
        )
        let extractUserPrompt = extractPayload.messages.map(\.content).joined(separator: "\n")
        let linShort = extractPayload.mapping.entities.shortID(for: lin.id) ?? ""
        let goalShort = extractPayload.mapping.facts.shortID(for: goalFact.id) ?? ""
        #expect(extractUserPrompt.contains("外冷内热，谨慎克制"))
        #expect(extractUserPrompt.contains("言简意赅，较少寒暄"))
        #expect(extractUserPrompt.contains("\(goalShort)[goal]=去老码头查铜牌"))

        let unchangedJSON = """
        {"entities":[{"id":"\(linShort)","changed":false,"kind":"character","name":"林昭"}],"facts":[],"negated_fact_ids":[]}
        """
        let unchangedRes = try EntityExtractor.parseEntitiesAndFacts(
            from: unchangedJSON,
            excerpt: "茶室内灯影摇曳，林昭静静坐着。",
            nodeID: "n3",
            existingPages: [lin],
            existingFactsByEntity: factsByEntity,
            idMapping: extractPayload.mapping,
            now: t0.addingTimeInterval(20)
        )
        #expect(unchangedRes.upserts.isEmpty)

        let snapshotUpdateJSON = """
        {"entities":[{"id":"\(linShort)","changed":true,"kind":"character","name":"林昭","identity":"巡夜捕快","summary":"巡夜捕快。性格外冷内热，经历风波后更显沉稳，不再执着旧案。","voice_profile":"言简意赅，较少寒暄。"}],"facts":[],"negated_fact_ids":["\(goalShort)"]}
        """
        let snapshotRes = try EntityExtractor.parseEntitiesAndFacts(
            from: snapshotUpdateJSON,
            excerpt: "茶室内灯影摇曳，林昭放下旧案，沉稳坐定。",
            nodeID: "n3",
            existingPages: [lin],
            existingFactsByEntity: factsByEntity,
            idMapping: extractPayload.mapping,
            now: t0.addingTimeInterval(25)
        )
        let updatedLin = snapshotRes.upserts.first { $0.id == lin.id }
        #expect(updatedLin != nil)
        #expect(!(updatedLin?.summary.contains("谨慎克制") ?? true))
        #expect(!(updatedLin?.summary.contains("巡夜捕快") ?? true))
        #expect(updatedLin?.summary.contains("不再执着旧案") == true)
        #expect(snapshotRes.factEvents.contains { $0.isRetracted && $0.attribute == "goal" })

        let liveDeltaPayload = DeltaExtractor.buildExtractionPayload(
            excerpt: "林昭收起名帖，不再去老码头查铜牌，转身推门走了出去。",
            knownEntities: [lin],
            existingFactsByEntity: factsByEntity,
            activeThreads: [],
            activeEvents: []
        )
        let liveGoalShort = liveDeltaPayload.mapping.facts.shortID(for: goalFact.id) ?? ""
        let liveDeltaJSON = """
        {"new_entities":[],"facts":[{"entity_id":"E1","attribute":"action","value":"转身推门走了出去","quote":"转身推门走了出去"}],"negated_fact_ids":["\(liveGoalShort)"],"beliefs":[],"threads":[],"events":[]}
        """
        let liveParsed = try DeltaExtractor.parseDelta(
            from: liveDeltaJSON,
            excerpt: "林昭收起名帖，不再去老码头查铜牌，转身推门走了出去。",
            nodeID: "n_live",
            knownEntities: [lin],
            existingFactsByEntity: factsByEntity,
            idMapping: liveDeltaPayload.mapping,
            now: t0.addingTimeInterval(30)
        )
        #expect(liveParsed.delta.factEvents.count == 1)
        #expect(liveParsed.delta.factEvents[0].isRetracted && liveParsed.delta.factEvents[0].attribute == "goal")

        let bloatedLin = EntityPage(
            id: lin.id,
            kind: .character,
            name: "林昭",
            summary: "巡夜捕快。性格外冷内热。性格外冷内热。",
            identity: "巡夜捕快",
            voiceProfile: "性格外冷内热。说话简短。",
            updatedAt: t0
        )
        let consolidationCandidates = EntityExtractor.entitiesNeedingConsolidation(
            pages: [bloatedLin, shen],
            factsByEntity: factsByEntity,
            touchCounts: [bloatedLin.id: 1, shen.id: 1]
        )
        let consolPayload = EntityExtractor.buildConsolidationPayload(
            pages: consolidationCandidates,
            factsByEntity: factsByEntity
        )
        let consolLinShort = consolPayload.mapping.entities.shortID(for: bloatedLin.id) ?? ""
        let consolGoalShort = consolPayload.mapping.facts.shortID(for: goalFact.id) ?? ""
        let consolJSON = """
        {"entities":[{"id":"\(consolLinShort)","changed":true,"identity":"巡夜捕快","summary":"巡夜捕快。性格外冷内热。","voice_profile":"说话简短。"}],"negated_fact_ids":["\(consolGoalShort)"]}
        """
        let consolDelta = try EntityExtractor.parseConsolidationResult(
            from: consolJSON,
            targetPages: consolidationCandidates,
            factsByEntity: factsByEntity,
            idMapping: consolPayload.mapping,
            nodeID: "n_consol",
            now: t0.addingTimeInterval(40)
        )
        #expect(consolidationCandidates.contains { $0.id == bloatedLin.id })
        #expect(consolDelta.episodicEvents.isEmpty && consolDelta.removedEpisodicEventIDs.isEmpty)
        #expect(consolDelta.entityPageReplacements.first?.summary == "性格外冷内热。")
        #expect(consolDelta.entityPageReplacements.first?.voiceProfile == "说话简短。")
        #expect(consolDelta.factEvents.contains { $0.isRetracted && $0.attribute == "goal" })
    }

    @Test("角色扮演剧情走向与正交维度轮换")
    func roleplayStoryChoicesAndAxes() {
        let t0 = Date(timeIntervalSince1970: 1_796_500_000)
        let lin = EntityPage(
            id: "c_lin",
            kind: .character,
            name: "林昭",
            summary: "外冷内热，谨慎克制",
            identity: "巡夜捕快",
            voiceProfile: "言简意赅，较少寒暄",
            hardBoundaries: ["绝不背叛师门"],
            updatedAt: t0
        )
        let shen = EntityPage(
            id: "c_shen",
            kind: .character,
            name: "沈清秋",
            summary: "城府较深，说话留三分余地",
            identity: "茶室掌柜",
            updatedAt: t0.addingTimeInterval(5)
        )
        var choiceState = NarrativeSnapshot(
            atNodeID: "n2",
            pathNodeIDs: ["root", "n1", "n2"],
            entityPages: [lin.id: lin, shen.id: shen]
        )
        choiceState.epistemicBeliefs = [
            "b_pov_secret": EpistemicBelief(
                characterID: lin.id,
                topic: "茶室密信",
                believedTruth: "尚不知沈清秋暗藏调令",
                knowsSecret: false,
                updatedAtNodeID: "n2"
            )
        ]
        let planningMessages = StoryChoicePlanner.buildPlanningMessages(
            state: choiceState,
            manuscriptTail: "雨声渐缓，林昭把空茶盏推到桌边，问沈清秋这两日店铺可还安稳。",
            desiredCount: 3,
            context: StoryPlanningContext(
                globalPreset: "风格为温馨市井日常，严禁把普通街坊对话写成权谋算计。",
                povCharacterID: lin.id,
                recentUserIntents: ["写两人在雨后收拾茶铺"],
                excludedTitles: ["茶室闲聊试探"],
                preferredAxes: [.proactiveAction, .epistemicShift, .slowBurnSetup]
            )
        )
        let planningSystem = planningMessages.first?.content ?? ""
        let planningAll = planningMessages.map(\.content).joined(separator: "\n")
        let secondBatchAxes = StoryChoicePlanner.sampleAxes(
            count: 3,
            excluding: [.proactiveAction, .epistemicShift, .slowBurnSetup]
        )
        #expect(planningAll.contains("温馨市井日常"))
        #expect(planningAll.contains("严禁把普通街坊对话写成权谋算计"))
        #expect(planningAll.contains("外冷内热，谨慎克制"))
        #expect(planningAll.contains("言简意赅，较少寒暄"))
        #expect(planningAll.contains("绝不背叛师门"))
        #expect(planningAll.contains("尚不知沈清秋暗藏调令"))
        #expect(planningSystem.contains("（主动推进）") && planningSystem.contains("（信息差）") && planningSystem.contains("（蓄势缓冲）"))
        #expect(planningAll.contains("茶室闲聊试探") && planningAll.contains("写两人在雨后收拾茶铺"))
        #expect(Set(secondBatchAxes).isDisjoint(with: [.proactiveAction, .epistemicShift, .slowBurnSetup]))
        #expect(!planningSystem.contains("冲突焦点") && !planningSystem.contains("风险、悬念"))
    }

    @Test("默认去 AI 味规则、Tier 0 稳态、短正文质心冷启动与尾部预设锚定")
    func stylePipelineCoherenceAndAntiDialogueBias() {
        let t0 = Date(timeIntervalSince1970: 1_797_000_000)
        let centroid = CorpusEntry(
            id: "c_cent_long",
            source: "样本",
            title: "全书质心",
            text: "质心独家标记片段：风掠过青砖屋檐。"
        )
        let ws = NarrativeState(
            storyGraph: StoryGraph.makeInitial(rootID: "root", now: t0),
            preservedStyle: StyleDistillation(
                styleTemplate: "短句推进，动作承托对白。",
                centroidExemplar: centroid,
                exemplars: [centroid]
            )
        )
        var config = NarrativePromptConfig()
        #expect(config.aiFlavorRules == NarrativePromptConfig.defaultAIFlavorRules)
        #expect(!config.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!config.aiFlavorRules.contains("多用短句"))

        config.globalPreset = "保持冷静现实主义。"
        config.aiFlavorRules = "禁用空泛感官陈词。"
        config.corpusEnabled = true

        let shortManuscript = "雨落石阶，林昭收拢伞面走入檐下。"
        let shortPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: shortManuscript,
            history: [],
            userInstruction: "继续写林昭进屋",
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .standard,
            inputBudget: 24_000,
            enableTools: false
        )
        let longManuscript = String(repeating: shortManuscript, count: 70)
        let longPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: longManuscript,
            history: [],
            userInstruction: "继续写林昭进屋",
            config: config,
            enabledUniverseEntryIDs: [],
            tailTier: .standard,
            inputBudget: 24_000,
            enableTools: false
        )
        let shortTail = shortPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
        let longTail = longPrompt.messages.dropFirst().map(\.content).joined(separator: "\n")
        let fp = StyleDistiller.analyzeFingerprint(longManuscript)
        let overviewSample = StyleDistiller.buildOverviewSample(from: longManuscript, tokenBudget: 600)
        let distillText = StyleDistiller.distillMessages(
            sampleText: longManuscript,
            fingerprint: fp,
            existingTemplate: "",
            inputBudget: 12_000
        ).map(\.content).joined(separator: "\n")
        let refRendered = StyleDistiller.styleReferenceBlock(
            from: [
                StyleCorpusSample(
                    libraryID: "l",
                    libraryName: "样",
                    entryID: "e1",
                    entryName: "白描节奏",
                    category: "仿写样本",
                    text: "石阶湿滑，风从廊下穿过。"
                )
            ],
            maxSamples: 1
        ).block?.rendered ?? ""
        let expectedTailPreset = ContextOrchestrator.buildTailPresetReinforcement(globalPreset: config.globalPreset)
        #expect(shortPrompt.frozenSystemPrefix == longPrompt.frozenSystemPrefix)
        #expect(!longPrompt.frozenSystemPrefix.contains("质心独家标记片段"))
        #expect(shortTail.contains("质心独家标记片段") && !longTail.contains("质心独家标记片段"))
        #expect(!expectedTailPreset.isEmpty && longTail.contains(expectedTailPreset))
        #expect(!longTail.contains("【规则优先级】"))
        #expect(!overviewSample.contains("[全书约"))
        #expect(refRendered.contains("technique=\"") && !refRendered.contains("技法要求："))
        #expect(distillText.contains("节奏与对白基线") && distillText.contains("本书应避开的写法") && !distillText.contains("碎对话问答"))
    }

    @Test("ReFold 存根清理与叙事状态超预算 retryAfterTrimming 收敛")
    func budgetTrimmingAndStubCleanup() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_800_000)
        let graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
        var workspace = NarrativeState(storyGraph: graph)
        try workspace.synchronizeMaterializedHead()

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
        #expect(shrunk.updatedBoundary.foldedStepNotes.isEmpty)
        #expect(shrunk.updatedBoundary.deduplicatedStubs.isEmpty)

        let longBody = String(repeating: "城楼夜雪落满石阶与铁甲。", count: 500)
        let tightSnapshot = WriterPromptSnapshot(
            action: .send(instruction: "继续写城楼"),
            manuscript: longBody,
            messages: [],
            config: NarrativePromptConfig(),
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
        if case .prepared(let trimmedPrepared) = trimResult {
            #expect(trimmedPrepared.estimatedInputTokens <= 1_800)
            #expect(trimmedPrepared.updatedReFoldBoundary != nil)
        } else {
            Issue.record("叙事状态超预算时 retryAfterTrimming 应成功收敛至预算以内")
        }
    }

    @Test("一跳离场实体扩展、BM25 近因决胜与增量解析新实体发现")
    func oneHopRecallAndBM25RecencyTiebreak() throws {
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
        let oneHopPrompt = ContextOrchestrator.compose(
            workspace: oneHopWS,
            manuscript: "林昭独自站在老码头石阶前。",
            history: [],
            userInstruction: "林昭查看码头潮水",
            config: NarrativePromptConfig(),
            enabledUniverseEntryIDs: [],
            tailCodePointLimitOverride: 40,
            inputBudget: 16_000,
            enableTools: false
        )
        let oneHopJoined = oneHopPrompt.messages.map(\.content).joined(separator: "\n")
        #expect(oneHopPrompt.onStageEntityIDs.contains("c_lin"))
        #expect(!oneHopPrompt.onStageEntityIDs.contains("c_zhao"))
        #expect(oneHopJoined.contains("【关联离场实体（一跳）】"))
        #expect(oneHopJoined.contains("赵二") && oneHopJoined.contains("漕帮暗桩"))

        var recencyBM25 = ManuscriptIndex.IncrementalBM25Index()
        let rP0 = "青铜短匙静静躺在潮湿石缝里。"
        let rP1 = String(repeating: "风吹过长廊暮色渐沉。", count: 3)
        let rP2 = "青铜短匙静静躺在潮湿石缝里。"
        _ = recencyBM25.updatePage(index: 0, text: rP0, utf16Start: 0)
        _ = recencyBM25.updatePage(index: 1, text: rP1, utf16Start: (rP0 as NSString).length + 2)
        _ = recencyBM25.updatePage(index: 2, text: rP2, utf16Start: (rP0 as NSString).length + (rP1 as NSString).length + 4)
        let recencyHits = recencyBM25.recall(
            queryTerms: ["青铜短匙"],
            instructionText: "石缝",
            excludeTrailingUTF16: 0,
            maxResults: 1,
            maxTokens: 500
        )
        #expect(recencyHits.first?.index == 2 && recencyHits.first?.text == rP2)

        let excerpt = "沈清秋推开松鹤楼的后门，低声提起那只南诏秘匣。"
        let discoveryJSON = """
        {"new_entities":[
          {"name":"林昭","kind":"character","identity":"重复实体"},
          {"name":"松鹤楼","kind":"location","identity":"南城茶楼","quote":"松鹤楼的后门"},
          {"name":"南诏秘匣","kind":"artifact","identity":"紫檀木盒","aliases":["秘匣"]},
          {"name":"莫须有刺客","kind":"character","identity":"原文不存在"}
        ],"facts":[]}
        """
        let discovered = try DeltaExtractor.parseDelta(from: discoveryJSON, excerpt: excerpt, nodeID: "main_1", knownEntities: [lin])
        #expect(discovered.delta.entityPageUpserts.count == 2)
        #expect(Set(discovered.delta.entityPageUpserts.map(\.name)) == ["松鹤楼", "南诏秘匣"])
    }

    @Test("激活 POV 无盲区限知约束与头节点账本修订")
    func povDirectiveAndHeadLedgerAmendments() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_200_000)
        var graph = StoryGraph.makeInitial(rootID: "root", summary: "开篇", now: t0)
        let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", summary: "谨慎克制", identity: "守码头人", updatedAt: t0)
        try graph.appendNode(
            PlotNode(
                id: "commit_1",
                parentID: "root",
                summary: "采纳正文：雨夜登船",
                manuscriptAnchor: TextSpanAnchor.make(pageIndex: 0, utf16Start: 0, utf16Length: 10, quote: "雨夜登船。", paragraphText: "雨夜登船。"),
                delta: PlotNodeDelta(entityPageUpserts: [lin]),
                createdAt: t0.addingTimeInterval(10)
            )
        )
        try graph.appendNode(PlotNode(id: "plan_1", parentID: "commit_1", summary: "码头当面拆穿假信", createdAt: t0.addingTimeInterval(20)))
        var ws = NarrativeState(storyGraph: graph)
        try ws.synchronizeMaterializedHead()
        ws.activePOVCharacterID = "c_lin"

        let config = NarrativePromptConfig()
        let omniPrompt = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: "雨夜登船。",
            history: [],
            userInstruction: "继续写",
            config: config,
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
            config: config,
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
            config: config
        )
        let rewriteText = rewriteMessages.map(\.content).joined(separator: "\n")
        #expect(omniPrompt.frozenSystemPrefix == povPrompt.frozenSystemPrefix)
        #expect(povText.contains("【当前叙事视角（POV：林昭）】"))
        #expect(povText.contains("林昭（当前视角）"))
        #expect(rewriteText.contains("【当前叙事视角（POV：林昭）】"))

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
        _ = try ws.amendHeadLedger(PlotNodeDelta(threadEvents: [amendedThread]), timestamp: t0.addingTimeInterval(40))
        #expect(ws.storyGraph.nodes.count == nodeCountBeforeAmend)
        #expect(ws.storyGraph.headNodeID == headBeforeAmend)
        #expect(ws.storyGraph.plannedBeatSummary() == "码头当面拆穿假信")
        #expect(ws.currentState().threads["th_amend"]?.goal == "查清假信笔迹来源")
        ws.realignLedgersToHead()
        #expect(ws.currentState().threads["th_amend"]?.goal == "查清假信笔迹来源")
    }

    @Test("四类档案分化、常驻世界观进 Tier 0 与触发词唤醒")
    func entityOntologyAndLoreActivation() throws {
        let roundTripPage = EntityPage(
            id: "lore_roundtrip",
            kind: .lore,
            name: "灵气潮汐",
            triggerKeywords: ["灵气"],
            activationMode: .always,
            summary: "满月时灵气暴涨",
            identity: "灵力体系"
        )
        let decodedPage = try JSONDecoder().decode(EntityPage.self, from: try JSONEncoder().encode(roundTripPage))
        #expect(decodedPage == roundTripPage)

        let alwaysLore = EntityPage(id: "lore_always", kind: .lore, name: "灵力反噬铁律", activationMode: .always, summary: "越阶强行催动秘术必损经脉", identity: "修炼法则", hardBoundaries: ["筑基期不可承受元婴灵压"])
        let triggeredLore = EntityPage(id: "lore_keyword", kind: .lore, name: "天机阁密律", triggerKeywords: ["星盘", "问卜"], activationMode: .mentioned, summary: "卜算天机须折寿三年", identity: "宗门制度", hardBoundaries: ["不得向外人泄露卦象代价"])
        let hero = EntityPage(id: "c_hero", kind: .character, name: "林昭", summary: "性格谨慎", identity: "北境斥候", voiceProfile: "短句寡言", hardBoundaries: ["绝不背弃同袍"])
        let inn = EntityPage(id: "l_inn", kind: .location, name: "松鹤楼", summary: "临街两层木楼，二楼雅间直通后巷屋檐", identity: "城南茶楼", voiceProfile: "不应出现在地点渲染中的残留声线", hardBoundaries: ["后门子时落锁"])
        let relic = EntityPage(id: "a_relic", kind: .artifact, name: "玄铁星盘", triggerKeywords: ["推演"], summary: "掌心大小的乌铁圆盘，盘面刻二十八宿", identity: "林昭贴身持有", hardBoundaries: ["每日至多催动一次"])

        var state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"])
        for page in [alwaysLore, triggeredLore, hero, inn, relic] {
            state.entityPages[page.id] = page
        }
        state.epistemicBeliefs["b_inn_leak"] = EpistemicBelief(id: "b_inn_leak", characterID: "l_inn", topic: "误挂给地点的认知", believedTruth: "不应出现", knowsSecret: true, updatedAtNodeID: "root")

        let frozen = ContextOrchestrator.buildFrozenSystemPrefix(
            globalPreset: "",
            aiFlavorRules: "",
            skills: [],
            universes: [],
            preservedStyle: StyleDistillation(),
            alwaysOnLorePages: [alwaysLore, hero]
        )
        #expect(frozen.contains("【常驻世界观】") && frozen.contains("灵力反噬铁律") && frozen.contains("筑基期不可承受元婴灵压") && !frozen.contains("林昭"))

        let cone = ContextOrchestrator.buildQueryConeBlock(
            state: state,
            scanText: "林昭推开松鹤楼后窗，指尖在玄铁星盘边缘一按，借星盘推演今夜祸福。",
            povCharacterID: "c_hero"
        )
        #expect(cone.block.contains("【当前在场人物与认知边界】") && cone.block.contains("【当前地点】") && cone.block.contains("【当前物件】") && cone.block.contains("【相关世界观】"))
        #expect(cone.block.contains("天机阁密律") && !cone.block.contains("灵力反噬铁律"))
        #expect(!cone.block.contains("不应出现在地点渲染中的残留声线") && !cone.block.contains("误挂给地点的认知"))

        let extractorJSON = #"{"entities":[{"id":"","kind":"世界观","name":"血契反噬","trigger_keywords":["血誓","契印"],"activation_mode":"always","identity":"禁术体系","summary":"背誓者心脉俱断"}]}"#
        let parsedEntities = try EntityExtractor.parseEntities(from: extractorJSON, existingPages: [])
        #expect(parsedEntities.upserts.first?.kind == .lore)
        #expect(parsedEntities.upserts.first?.activationMode == .always)
        #expect(parsedEntities.upserts.first?.triggerKeywords == ["血誓", "契印"])
    }

    @Test("冷同步事件抽取、臆测过滤与场景门控伏笔一跳召回")
    func episodicExtractionAndSceneGatedThreads() throws {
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
        var ws = NarrativeState(storyGraph: StoryGraph.makeInitial(rootID: rootID, initialDelta: initDelta, now: t0))
        let importedState = try ws.materializedState()

        let excerpt = "沈清秋在松鹤楼低声拆穿了假信，林昭这才明白旧案另有主谋。"
        let deltaJSON = """
        {
          "facts": [{"entity_id":"c_lin","attribute":"relation:沈清秋","value":"已识破沈清秋暗中查案","quote":"沈清秋在松鹤楼低声拆穿了假信"}],
          "beliefs": [
            {"character_id":"c_lin","topic":"常规猜测","believed_truth":"猜测对方想喝茶","knows_secret":false,"quote":""},
            {"character_id":"c_lin","topic":"旧案主谋","believed_truth":"意识到另有主谋","knows_secret":true,"quote":"旧案另有主谋"}
          ],
          "events": [{"id":"","title":"松鹤楼拆信","arc":"南疆追查线","scene":"松鹤楼","participants":["林昭","沈清秋"],"cause":"假信引蛇出洞","development":"当面对质","outcome":"识破主谋线索","status":"resolved","quote":"沈清秋在松鹤楼低声拆穿了假信"}],
          "threads": []
        }
        """
        let parsed = try DeltaExtractor.parseDelta(from: deltaJSON, excerpt: excerpt, nodeID: "n1", knownEntities: Array(importedState.entityPages.values), now: t0.addingTimeInterval(20))
        #expect(parsed.droppedSpeculativeCount >= 1)
        #expect(parsed.delta.epistemicBeliefs.count == 1 && parsed.delta.epistemicBeliefs.first?.authority == .canonProseQuote)
        #expect(parsed.delta.episodicEvents.count == 1 && parsed.delta.episodicEvents.first?.status == .resolved)
        #expect(parsed.delta.factEvents.first?.attribute == "relation:沈清秋")

        ws.applyLedgerDelta(
            PlotNodeDelta(
                factEvents: [WorldFactEvent(id: "f_zhao_only_attr", entityID: "c_lin", attribute: "relation:赵二", value: "可随时联络的暗线", nodeID: "root", authority: .canonProseQuote, createdAt: t0.addingTimeInterval(5))],
                threadEvents: [
                    ProspectiveThreadEvent(id: "p_rel_ready", threadID: "th_dock_ready", kind: .plant, goal: "林昭交付老码头暗格钥匙", activationCue: "老码头交接", relatedEntityIDs: ["c_lin"], nodeID: "root", createdAt: t0),
                    ProspectiveThreadEvent(id: "r_rel_ready", threadID: "th_dock_ready", kind: .promoteReady, nodeID: "root", createdAt: t0.addingTimeInterval(1)),
                    ProspectiveThreadEvent(id: "p_unrel_1", threadID: "th_unrel_1", kind: .plant, goal: "无关伏笔甲", relatedEntityIDs: ["c_shen"], nodeID: "root", createdAt: t0),
                    ProspectiveThreadEvent(id: "r_unrel_1", threadID: "th_unrel_1", kind: .promoteReady, nodeID: "root", createdAt: t0.addingTimeInterval(1)),
                    ProspectiveThreadEvent(id: "p_pend_hit", threadID: "th_pend_hit", kind: .plant, goal: "暗夜钟声响起后验证暗号", activationCue: "暗夜钟声", relatedEntityIDs: [], evidenceAnchor: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "巷口铜钟三响"), nodeID: "root", createdAt: t0),
                    ProspectiveThreadEvent(id: "p_pend_entity_only", threadID: "th_pend_entity_only", kind: .plant, goal: "血月升起后揭开血契", activationCue: "血月升起", relatedEntityIDs: ["c_lin"], nodeID: "root", createdAt: t0),
                ]
            ),
            sourceNodeID: "root"
        )
        let stateForCone = ws.currentState()
        let cone = ContextOrchestrator.buildQueryConeBlock(state: stateForCone, scanText: "林昭独自走在雨巷中，听见远处传来暗夜钟声。")
        #expect(cone.block.contains("【相关关键事件】") && cone.block.contains("雾港码头密会"))
        #expect(cone.block.contains("【关联离场实体（一跳）】") && cone.block.contains("赵二"))
        #expect(cone.block.contains("林昭交付老码头暗格钥匙") && !cone.block.contains("无关伏笔甲"))
        #expect(cone.block.contains("暗夜钟声响起后验证暗号") && cone.block.contains("巷口铜钟三响"))
        #expect(!cone.block.contains("th_pend_entity_only"))

        let extractionText = DeltaExtractor.buildExtractionPayload(
            excerpt: "巷口铜钟再响，林昭轻声对出了暗号。",
            knownEntities: [],
            activeThreads: Array(stateForCone.threads.values),
            activeEvents: []
        ).messages.map(\.content).joined(separator: "\n")
        #expect(extractionText.contains("暗夜钟声") && extractionText.contains("巷口铜钟三响") && extractionText.contains("satisfied"))

        ws.anchorIndex = AnchorIndex(
            version: 1,
            anchors: [MechanicalAnchor(id: "anc_clock", kind: .artifactOrCount, surfaceText: "铜钟", span: TextSpanAnchor.make(utf16Start: 0, utf16Length: 6, quote: "巷口铜钟三响"))],
            indexedUTF16Length: 120
        )
        let composedWithPrefetch = ContextOrchestrator.compose(
            workspace: ws,
            manuscript: "第一章 雾港旧事：巷口铜钟三响。\n\n第五章 雨巷：林昭听见远处传来暗夜钟声。",
            history: [],
            userInstruction: "林昭留意铜钟动静",
            config: NarrativePromptConfig(),
            enabledUniverseEntryIDs: [],
            tailCodePointLimitOverride: 30,
            inputBudget: 16_000,
            enableTools: false
        )
        let prefetchJoined = composedWithPrefetch.messages.map(\.content).joined(separator: "\n")
        #expect(prefetchJoined.contains(ContextOrchestrator.lexicalPrefetchPrecedenceRule))
    }

    @Test("上下文剪枝、换场起点隔离与检索防回流")
    func contextPruningAndSceneBoundary() throws {
        let excludedMsg = ChatMessage(id: "m_ex", role: .assistant, content: "废弃支线里的铁锚与湿冷石阶", contextMode: .excluded)
        var prunedMsg = ChatMessage(id: "m_sum", role: .assistant, content: "大段繁复的前场感官与心理独白", contextMode: .summaryOnly, prunedSummary: "林昭深夜在旧码头修好油灯后离开。")
        prunedMsg.setReasoning("长串前场推理过程", forVariant: 0)
        let normalMsg = ChatMessage(id: "m_ok", role: .user, content: "次日上午两人来到茶室会面")

        let converted = PromptPrimitives.llmMessages(from: [excludedMsg, prunedMsg, normalMsg], reasoningPolicy: .recentTwo)
        let convertedJoined = converted.map(\.content).joined(separator: "\n")
        #expect(converted.count == 2)
        #expect(!convertedJoined.contains("湿冷石阶") && !convertedJoined.contains("心理独白"))
        #expect(convertedJoined.contains("[前情摘要：林昭深夜在旧码头修好油灯后离开。]"))
        #expect(converted.first?.reasoningContent == nil)

        let part1 = "前夜沈清秋在旧码头仓库里的漫长独白与感官细节描写。"
        let part2 = "清晨阳光照进茶室，沈清秋把账本推了过来。"
        let fullBody = part1 + "\n\n" + part2
        let boundaryOffset = (part1 + "\n\n" as NSString).length

        var scopedWorkspace = NarrativeState()
        scopedWorkspace.entityPages["c_shen"] = EntityPage(id: "c_shen", kind: .character, name: "沈清秋", enabled: true)
        scopedWorkspace.anchorIndex = AnchorIndex(
            anchors: [
                MechanicalAnchor(
                    kind: .location,
                    surfaceText: "旧码头",
                    canonicalEntityID: "c_shen",
                    span: TextSpanAnchor(pageIndex: 0, utf16Start: 6, utf16Length: 9, quote: "旧码头仓库里的漫长独白", paragraphHash: "p0")
                )
            ],
            indexedUTF16Length: (fullBody as NSString).length
        )
        var boundaryBM25 = ManuscriptIndex.IncrementalBM25Index()
        _ = boundaryBM25.updatePage(index: 0, text: fullBody, utf16Start: 0)

        let config = NarrativePromptConfig()
        let scoped = ContextOrchestrator.compose(
            workspace: scopedWorkspace,
            manuscript: fullBody,
            history: converted,
            userInstruction: "写两人在茶室里的对话交锋，不要提及旧码头",
            config: config,
            enabledUniverseEntryIDs: [],
            sceneBoundaryOffset: boundaryOffset,
            inputBudget: 16_000,
            enableTools: false,
            bm25Index: boundaryBM25
        )
        let scopedJoined = scoped.messages.map(\.content).joined(separator: "\n")
        #expect(!scopedJoined.contains("漫长独白与感官细节描写") && !scopedJoined.contains("旧码头仓库里的漫长独白"))
        #expect(scopedJoined.contains("沈清秋把账本推了过来"))

        let atEndBoundary = (fullBody as NSString).length
        let atEndComposed = ContextOrchestrator.compose(
            workspace: scopedWorkspace,
            manuscript: fullBody,
            history: [],
            userInstruction: "旧码头与沈清秋接下来的安排",
            config: config,
            enabledUniverseEntryIDs: [],
            sceneBoundaryOffset: atEndBoundary,
            inputBudget: 16_000,
            enableTools: false,
            bm25Index: boundaryBM25
        )
        let atEndJoined = atEndComposed.messages.map(\.content).joined(separator: "\n")
        #expect(!atEndJoined.contains("漫长独白与感官细节描写") && !atEndJoined.contains("旧码头仓库里的漫长独白"))

        let fallbackComposed = ContextOrchestrator.compose(
            workspace: scopedWorkspace,
            manuscript: fullBody,
            history: [],
            userInstruction: "旧码头",
            config: config,
            enabledUniverseEntryIDs: [],
            sceneBoundaryOffset: boundaryOffset,
            tailCodePointLimitOverride: 8,
            inputBudget: 16_000,
            enableTools: false,
            bm25Index: nil
        )
        #expect(!fallbackComposed.messages.map(\.content).joined(separator: "\n").contains("漫长独白与感官细节描写"))

        let emptySceneTail = ContextOrchestrator.effectiveTailText(
            manuscript: fullBody,
            continuationAnchor: nil,
            sceneBoundaryOffset: atEndBoundary,
            tailTier: .standard
        )
        #expect(emptySceneTail.tailText.isEmpty)
    }

    @Test("两阶段全书同步、人物摘要注入与顺时序事件视野")
    func twoStageSyncAndCharacterSummaryInjection() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_300_000)
        let lin = EntityPage(id: "char_lin", kind: .character, name: "林昭", summary: "外冷内热，行事慎密", identity: "雾港旧书店掌柜", voiceProfile: "言简意赅，少用虚词", hardBoundaries: ["绝不在外人面前暴露左手旧伤"], updatedAt: t0)
        let excerpt = "茶室内，林昭把青铜钥匙拍在桌上，沉声道：“沈清秋，账本就在码头地窖。”沈清秋脸色微变，这才知道地窖早在半月前就已易主。"

        let stage1Payload = EntityExtractor.buildExtractionPayload(manuscriptTail: excerpt, leadingContext: "夜雨未歇，两人刚从巷口闪进茶室。", existingPages: [lin], includeFacts: true)
        let linShort1 = stage1Payload.mapping.entities.shortID(for: lin.id) ?? ""
        let stage1PromptText = stage1Payload.messages.map(\.content).joined(separator: "\n")
        #expect(!linShort1.isEmpty && stage1PromptText.contains("【前情参考") && stage1PromptText.contains("\"facts\""))

        let stage1Raw = """
        {
          "entities": [
            {"id": "\(linShort1)", "kind": "character", "name": "林昭", "summary": "外冷内热，行事慎密，当面摊牌试探沈清秋", "voice_profile": "语调沉冷"},
            {"id": "", "kind": "character", "name": "沈清秋", "aliases": ["沈姑娘"], "identity": "南疆暗探", "summary": "城府深沉，此时略显动容", "voice_profile": "字句试探", "hard_boundaries": ["不轻信口头承诺"]}
          ],
          "facts": [
            {"entity_id": "\(linShort1)", "attribute": "location", "value": "茶室", "quote": "茶室内，林昭把青铜钥匙拍在桌上"},
            {"entity_id": "NEW:沈清秋", "attribute": "relation:林昭", "value": "心生忌惮", "quote": "沈清秋脸色微变"},
            {"entity_id": "unknown_orphan_id", "attribute": "location", "value": "幽灵巷", "quote": "茶室内"}
          ]
        }
        """
        let stage1Parsed = try EntityExtractor.parseEntitiesAndFacts(from: stage1Raw, excerpt: excerpt, nodeID: "sync_stage1", existingPages: [lin], idMapping: stage1Payload.mapping, now: t0.addingTimeInterval(10))
        let shenPage = stage1Parsed.upserts.first { $0.name == "沈清秋" }
        let linUpdated = stage1Parsed.upserts.first { $0.id == lin.id }
        #expect(stage1Parsed.added == 1 && stage1Parsed.updated == 1)
        #expect(shenPage?.voiceProfile == "字句试探" && shenPage?.hardBoundaries == ["不轻信口头承诺"])
        #expect(linUpdated?.summary.contains("当面摊牌试探沈清秋") == true)
        #expect(stage1Parsed.factEvents.count == 2 && stage1Parsed.ungroundedFactCount == 1)

        let allEntities = [linUpdated ?? lin, shenPage].compactMap { $0 }
        let priorEvent = EpisodicEvent(id: "evt_teahouse", title: "茶室摊牌", arcTitle: "南疆追查线", scene: "茶室", participantEntityIDs: [lin.id], cause: "林昭携青铜钥匙赴约。", development: "双方刚落座试探。", status: .ongoing, nodeID: "root", updatedAt: t0)
        let thread = ProspectiveThread(id: "th_cellar", goal: "查明码头地窖真主", activationCue: "码头地窖", state: .pending, plantedAtNodeID: "root", updatedAtNodeID: "root")
        let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(excerpt: excerpt, knownEntities: allEntities, activeThreads: [thread], activeEvents: [priorEvent])
        let linShort2 = stage2Payload.mapping.entities.shortID(for: lin.id) ?? ""
        let shenShort2 = stage2Payload.mapping.entities.shortID(for: shenPage?.id ?? "") ?? ""
        let evShort2 = stage2Payload.mapping.events.shortID(for: priorEvent.id) ?? ""
        let thShort2 = stage2Payload.mapping.threads.shortID(for: thread.id) ?? ""
        let stage2Raw = """
        {
          "events": [{"id": "\(evShort2)", "title": "茶室摊牌", "participants": ["\(linShort2)", "\(shenShort2)"], "development": "林昭亮出青铜钥匙并点破地窖地址。", "outcome": "沈清秋惊觉地窖早已易主。", "status": "resolved", "quote": "账本就在码头地窖"}],
          "beliefs": [{"character_id": "\(shenShort2)", "topic": "码头地窖归属", "believed_truth": "地窖早在半月前就已易主", "knows_secret": true, "quote": "地窖早在半月前就已易主"}],
          "threads": [{"thread_id": "\(thShort2)", "action": "ready", "related_entity_ids": ["\(shenShort2)"], "quote": "账本就在码头地窖"}],
          "scene_card": "茶室亮出铜匙并揭晓地窖易主"
        }
        """
        let stage2Parsed = try DeltaExtractor.parsePlotDelta(from: stage2Raw, excerpt: excerpt, nodeID: "sync_stage2", knownEntities: allEntities, activeEvents: [priorEvent], idMapping: stage2Payload.mapping, now: t0.addingTimeInterval(20))
        #expect(stage2Parsed.delta.entityPageUpserts.isEmpty && stage2Parsed.delta.factEvents.isEmpty)
        #expect(stage2Parsed.delta.episodicEvents.first?.id == priorEvent.id)
        #expect(stage2Parsed.delta.episodicEvents.first?.participantEntityIDs == [lin.id, shenPage?.id ?? ""])
        #expect(stage2Parsed.delta.epistemicBeliefs.first?.characterID == shenPage?.id)
        #expect(stage2Parsed.delta.threadEvents.first?.threadID == thread.id)
        #expect(stage2Parsed.delta.pyramidPatch?.addedRecentSceneCards == ["茶室亮出铜匙并揭晓地窖易主"])

        var eventsMap: [String: EpisodicEvent] = [:]
        for idx in 1...6 {
            let evtID = "evt_seq_\(idx)"
            eventsMap[evtID] = EpisodicEvent(id: evtID, title: "事件\(idx)", participantEntityIDs: [lin.id], status: .ongoing, nodeID: "root", updatedAt: t0.addingTimeInterval(TimeInterval(idx * 10)))
        }
        let checkState = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"], entityPages: Dictionary(uniqueKeysWithValues: allEntities.map { ($0.id, $0) }), episodicEvents: eventsMap)
        let cone = ContextOrchestrator.buildQueryConeBlock(state: checkState, scanText: "林昭走进茶室。")
        let idx1 = cone.block.range(of: "事件1")?.lowerBound
        let idx6 = cone.block.range(of: "事件6")?.lowerBound
        #expect(cone.block.contains("性格与背景：") && cone.block.contains("外冷内热，行事慎密"))
        if let idx1, let idx6 {
            #expect(idx1 < idx6)
        } else {
            Issue.record("事件顺序标记缺失")
        }
    }

    @Test("多厂商（Anthropic / Gemini）工具调用与结果序列化")
    func providerToolCallSerialization() {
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
        #expect(hasAnthropicToolUse && hasAnthropicToolResult && !anthropicTools.isEmpty)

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
        #expect(hasGeminiCall && hasGeminiResponse && !geminiTools.isEmpty)
    }
}
