import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runNarrativeOrchestratorAndHygieneChecks() {
        // 验证消费端提示词注意力排布、去重、无工具噪声裁剪与超长档案预算限制。
        check("narrative.orchestratorAttentionLayoutAndDedupe") {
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
            ws.storyGraph = StoryGraph.makeInitial(
                rootID: "root",
                summary: "开篇码头伏笔",
                now: t0
            )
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

            var settings = AppSettings()
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-flash")]
            settings.activeProviderID = settings.providers[0].id
            settings.corpusEnabled = true

            let instruction = "请紧接写林昭拆穿密信假印鉴的动作"
            let noToolsPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: fullManuscript,
                history: [],
                userInstruction: instruction,
                settings: settings,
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

            try expect(!noToolsMerged.contains("【全书实体与伏笔索引目录"), "无工具模式应移除工具目录")
            try expect(!noToolsMerged.contains(lin.id), "无工具模式应移除内部实体 ID")
            try expect(!noToolsMerged.contains("location="), "无工具模式应汉化事实键 location=")
            try expect(noToolsMerged.contains("位置：茶室"), "无工具模式应包含汉化事实「位置：茶室」")
            try expect(noToolsMerged.contains("与沈清秋关系：高度警惕"), "无工具模式应包含关系事实")
            try expectEqual(sceneCardCount, 1, "场景卡与因果祖先重复时应去重")
            try expect(!noToolsMerged.contains("性格与背景：\(longSummary)"), "超长简介应按预算裁剪")
            try expect(noToolsMerged.contains("核心性格冷静克制"), "裁剪后应保留开头核心性格")
            try expect(noToolsMerged.contains("屏息躲在茶楼暗格后"), "裁剪后应保留末尾近况")
            try expect(idxPrefetch != nil, "预检块缺失")
            try expect(idxStyle != nil, "文风块缺失")
            try expect(idxBody != nil, "正文块缺失")
            try expect(idxBeat != nil, "待写目标块缺失")
            try expect(idxInstr != nil, "用户指令缺失")
            if let idxPrefetch, let idxStyle, let idxBody, let idxBeat, let idxInstr {
                try expect(idxPrefetch < idxStyle, "预检块应在文风块之前")
                try expect(idxStyle < idxBody, "文风块应在正文块之前")
                try expect(idxBody < idxBeat, "正文块应在待写目标之前")
                try expect(idxBeat < idxInstr, "待写目标应紧贴指令之前")
            }

            let withToolsPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: fullManuscript,
                history: [],
                userInstruction: instruction,
                settings: settings,
                enabledUniverseEntryIDs: [],
                tailCodePointLimitOverride: 80,
                inputBudget: 16_000,
                enableTools: true,
                bm25Index: bm25
            )
            let withToolsMerged = withToolsPrompt.messages.map(\.content).joined(separator: "\n")
            try expect(
                withToolsMerged.contains("【全书实体与伏笔索引目录")
                    && withToolsMerged.contains(lin.id),
                "开启工具模式应保留精简索引目录与实体 ID 供按需查询"
            )

            return "消费端注意力排布 + 语义去噪 + 重复抑制 + 摘要预算 ok"
        }

        // 验证 Apple 平台 NLTokenizer 分词不产生跨词伪 bigram（纯核心抽取配额、grounding 与只读工具已由 TramaCoreTests 覆盖）。
        check("narrative.appleNLTokenizer") {
            let segmentedWords = ManuscriptIndex.tokenize("林昭在城隍庙找到青铜令牌")
            try expect(segmentedWords.contains("城隍庙"), "Apple NLTokenizer 分词应包含「城隍庙」(actual=\(segmentedWords))")
            try expect(!segmentedWords.contains("庙找"), "Apple NLTokenizer 分词不应产生跨词伪 bigram「庙找」")
            return "Apple NLTokenizer 分词 ok"
        }

        // 验证属性同义归一、同一 slotKey 时间线覆写、瞬时动作拦截与遗留脏事实撤回。
        check("narrative.factCanonicalizationAndRetraction") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            try expect(
                FactAttribute.canonical("当前位置") == "location"
                    && FactAttribute.canonical("所在") == "location"
                    && FactAttribute.canonical("短期目标") == "goal"
                    && FactAttribute.canonical("眼下状态") == "status"
                    && FactAttribute.canonical("对沈清秋") == "relation:沈清秋"
                    && FactAttribute.canonical("归属") == FactAttribute.Key.owner
                    && FactAttribute.canonical("行动") == nil
                    && FactAttribute.canonical("action") == nil,
                "属性规范化应归一中英文同义键并拦截瞬时动作"
            )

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
            let oldLocFact = WorldFactEvent(
                id: "f_loc_1",
                entityID: lin.id,
                attribute: "当前位置",
                value: "老码头",
                nodeID: "n1",
                createdAt: t0
            )
            let newLocFact = WorldFactEvent(
                id: "f_loc_2",
                entityID: lin.id,
                attribute: "location",
                value: "城西茶室",
                nodeID: "n2",
                createdAt: t0.addingTimeInterval(10)
            )
            let transientActionFact = WorldFactEvent(
                id: "f_action_bad",
                entityID: lin.id,
                attribute: "当前行动",
                value: "伸手端起茶杯抿了一口",
                nodeID: "n2",
                createdAt: t0.addingTimeInterval(10)
            )
            var state = NarrativeSnapshot(
                atNodeID: "n2",
                pathNodeIDs: ["root", "n1", "n2"],
                entityPages: [lin.id: lin]
            )
            StateReducer.apply(
                delta: PlotNodeDelta(factEvents: [oldLocFact]),
                nodeID: "n1",
                to: &state
            )
            StateReducer.apply(
                delta: PlotNodeDelta(factEvents: [newLocFact, transientActionFact]),
                nodeID: "n2",
                to: &state
            )
            let linFactsAfterMove = state.facts(for: lin.id)
            try expect(
                linFactsAfterMove.count == 1
                    && linFactsAfterMove.first?.attribute == "location"
                    && linFactsAfterMove.first?.value == "城西茶室",
                "同义属性应在时间线上互相覆盖，且瞬时行动不得写入设定与近况"
            )

            // 遗留的瞬时脏事实应可通过 isRetracted 撤回，不被 canonicalAttribute 误拦截
            let legacyActionFact = WorldFactEvent(
                id: "f_legacy_action",
                entityID: lin.id,
                attribute: "行动",
                value: "推门入室",
                nodeID: "n_legacy",
                authority: .canonProseQuote,
                createdAt: t0
            )
            var legacyState = NarrativeSnapshot(
                atNodeID: "n_legacy",
                pathNodeIDs: ["root", "n_legacy"],
                entityPages: [lin.id: lin],
                activeFacts: [legacyActionFact.slotKey: legacyActionFact]
            )
            let retractLegacyAction = WorldFactEvent(
                id: "f_legacy_retract",
                entityID: lin.id,
                attribute: "行动",
                value: "推门入室",
                nodeID: "n_legacy_clean",
                authority: .canonProseQuote,
                supersedesEventID: legacyActionFact.id,
                isRetracted: true,
                createdAt: t0.addingTimeInterval(5)
            )
            StateReducer.apply(
                delta: PlotNodeDelta(factEvents: [retractLegacyAction]),
                nodeID: "n_legacy_clean",
                to: &legacyState
            )
            try expect(
                legacyState.facts(for: lin.id).isEmpty,
                "遗留的瞬时脏事实应可被撤回事件清除"
            )
            return "属性规范覆写 + 瞬时动作拦截 + 遗留撤回 ok"
        }

        // 验证 ACTOR changed 门控、快照替换去重、negated_fact_ids 撤回与终态整理不触碰剧情线。
        check("narrative.worldUpdateChangedGateAndConsolidation") {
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
            let locFact = WorldFactEvent(
                id: "f_loc_2",
                entityID: lin.id,
                attribute: "location",
                value: "城西茶室",
                nodeID: "n2",
                createdAt: t0.addingTimeInterval(10)
            )
            let goalFact = WorldFactEvent(
                id: "f_goal_1",
                entityID: lin.id,
                attribute: "goal",
                value: "去老码头查铜牌",
                nodeID: "n1",
                createdAt: t0
            )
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
            try expect(
                extractUserPrompt.contains("外冷内热，谨慎克制")
                    && extractUserPrompt.contains("言简意赅，较少寒暄")
                    && extractUserPrompt.contains("\(goalShort)[goal]=去老码头查铜牌"),
                "实体抽取提示词应完整展示现有性格、说话风格与带短编号的当前近况"
            )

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
            try expect(unchangedRes.upserts.isEmpty, "changed=false 时不应改写或叠加既有实体档案")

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
            try expect(
                updatedLin != nil
                    && !(updatedLin?.summary.contains("谨慎克制") ?? true)
                    && !(updatedLin?.summary.contains("巡夜捕快") ?? true)
                    && (updatedLin?.summary.contains("不再执着旧案") ?? false)
                    && snapshotRes.factEvents.contains(where: { $0.isRetracted && $0.attribute == "goal" }),
                "changed=true 应替换为整合后的最新快照、剔除与身份重复的句子，并按 negated_fact_ids 撤回过时近况"
            )

            // 实时冷同步 negated_fact_ids + 拦截瞬时动作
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
            try expect(
                liveParsed.delta.factEvents.count == 1
                    && liveParsed.delta.factEvents[0].isRetracted
                    && liveParsed.delta.factEvents[0].attribute == "goal",
                "冷同步应拦截 action 瞬时动作并保留 negated_fact_ids 撤回事件"
            )

            // 终态实体整理 Pass：清理重复与过期近况，且严格不触碰 episodicEvents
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
            try expect(
                consolidationCandidates.contains(where: { $0.id == bloatedLin.id })
                    && consolDelta.episodicEvents.isEmpty
                    && consolDelta.removedEpisodicEventIDs.isEmpty
                    && consolDelta.entityPageReplacements.first?.summary == "性格外冷内热。"
                    && consolDelta.entityPageReplacements.first?.voiceProfile == "说话简短。"
                    && consolDelta.factEvents.contains(where: { $0.isRetracted && $0.attribute == "goal" }),
                "终态整理 Pass 应清理跨字段重复、撤回过时近况，且绝不叠加或修改剧情线"
            )
            return "changed 门控 + 快照替换 + 终态防叠加整理 ok"
        }

        // 验证剧情走向重构：接入全局预设、在场人设与 POV 盲区，去除博弈阴谋诱导词。
        check("narrative.roleplayStoryChoicesAndAxes") {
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
            try expect(
                planningAll.contains("温馨市井日常")
                    && planningAll.contains("严禁把普通街坊对话写成权谋算计")
                    && planningAll.contains("外冷内热，谨慎克制")
                    && planningAll.contains("言简意赅，较少寒暄")
                    && planningAll.contains("绝不背叛师门")
                    && planningAll.contains("尚不知沈清秋暗藏调令")
                    && planningSystem.contains("（主动推进）")
                    && planningSystem.contains("（信息差）")
                    && planningSystem.contains("（蓄势缓冲）")
                    && planningAll.contains("茶室闲聊试探")
                    && planningAll.contains("写两人在雨后收拾茶铺")
                    && Set(secondBatchAxes).isDisjoint(with: [.proactiveAction, .epistemicShift, .slowBurnSetup])
                    && !planningSystem.contains("冲突焦点")
                    && !planningSystem.contains("风险、悬念"),
                "剧情走向应采用正交推进维度与排重轮换，并继承全局基调、在场人设与视角盲区"
            )
            return "角色扮演剧情走向与正交维度轮换 ok"
        }

        // 验证重置本书状态清空叙事设定、剧情、规则、对话与定位状态，完整保留正文与章节。
        check("narrative.resetBookStatePreservesManuscript") {
            try SelfCheckRunner.withTempDirectory("reset-book") { root in
                let files = FileStore(root: root)
                let projectID = "reset-book-\(UUID().uuidString)"
                let chapter = Chapter(title: "第一章", location: 0)
                let dirtyPayload = ProjectPayload(
                    manuscript: "第一章 雨夜。\n\n林昭推门而入。",
                    chapters: [chapter],
                    messages: [ChatMessage(role: .user, content: "续写")],
                    continuationAnchor: 5,
                    sceneBoundaryOffset: 4,
                    composerDraft: "草稿"
                )
                let session = ProjectSession(
                    project: Project(id: projectID, title: "重置测试"),
                    payload: dirtyPayload,
                    store: files
                )
                session.conversation.requestSnapshots = [RequestSnapshot(modelId: "m1")]
                let sampleEntity = EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "谨慎")
                _ = try session.narrative.commitDelta(
                    PlotNodeDelta(
                        entityPageUpserts: [sampleEntity]
                    ),
                    summary: "初始化设定"
                )

                session.resetBookState()

                let resetState = session.narrative.ensureState().currentState()
                try expect(
                    session.manuscript == "第一章 雨夜。\n\n林昭推门而入。"
                        && session.payload.chapters == [chapter]
                        && resetState.entityPages.isEmpty
                        && resetState.activeFacts.isEmpty
                        && session.conversation.messages.isEmpty
                        && session.narrative.styleTemplate.isEmpty
                        && session.conversation.requestSnapshots.isEmpty
                        && session.payload.continuationAnchor == nil
                        && session.payload.sceneBoundaryOffset == nil
                        && session.conversation.composerDraft.isEmpty,
                    "重置本书应保留正文与章节，并彻底清空档案、剧情、世界书与对话状态"
                )
                return "重置本书状态（保留正文）ok"
            }
        }

        // 验证默认去 AI 味规则、Tier 0 缓存稳定性、短正文质心冷启动、样本包装清洗与尾部预设锚定。
        check("narrative.stylePipelineCoherenceAndAntiDialogueBias") {
            let t0 = Date(timeIntervalSince1970: 1_797_000_000)
            try expect(
                ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 100_000) == 64_000
                    && ReFoldManager.adaptiveHorizonTokens(effectiveInputBudget: 24_000) == 24_000,
                "ReFold 活跃窗口应统一封顶 64K，较小有效输入预算直接截顶"
            )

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
            var settings = AppSettings()
            try expect(
                settings.aiFlavorRules == AppSettings.defaultAIFlavorRules
                    && !settings.aiFlavorRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !settings.aiFlavorRules.contains("多用短句"),
                "默认去 AI 味规则应预置非空规范，不包含与断句规则冲突的短句引导"
            )
            settings.globalPreset = "保持冷静现实主义。"
            settings.aiFlavorRules = "禁用空泛感官陈词。"
            settings.corpusEnabled = true

            let shortManuscript = "雨落石阶，林昭收拢伞面走入檐下。"
            let shortPrompt = ContextOrchestrator.compose(
                workspace: ws,
                manuscript: shortManuscript,
                history: [],
                userInstruction: "继续写林昭进屋",
                settings: settings,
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
                settings: settings,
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
                    PromptAssembly.Corpus(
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

            let expectedTailPreset = ContextOrchestrator.buildTailPresetReinforcement(
                globalPreset: settings.globalPreset
            )
            try expect(
                shortPrompt.frozenSystemPrefix == longPrompt.frozenSystemPrefix
                    && !longPrompt.frozenSystemPrefix.contains("质心独家标记片段")
                    && shortTail.contains("质心独家标记片段")
                    && !longTail.contains("质心独家标记片段")
                    && !expectedTailPreset.isEmpty
                    && longTail.contains(expectedTailPreset)
                    && !longTail.contains("【规则优先级】")
                    && !overviewSample.contains("[全书约")
                    && refRendered.contains("technique=\"")
                    && !refRendered.contains("技法要求：")
                    && distillText.contains("节奏与对白基线")
                    && distillText.contains("本书应避开的写法")
                    && !distillText.contains("碎对话问答"),
                "应保证 Tier 0 字节稳定、短正文尾段回落质心、去除样本包装污染并在尾部锚定全局预设"
            )
            return "默认去 AI 味规则 + Tier 0 稳态 + 样本去污染 + 尾部预设锚定 ok"
        }

    }
}
#endif
