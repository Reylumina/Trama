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
            settings.providers = [ProviderSetting(kind: .deepseek, model: "deepseek-chat")]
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

        // 验证抽取端 20 实体上限、原文 grounding 门控、事件相关性排序与只读工具降级检出。
        check("narrative.extractionBoundsAndToolHardening") {
            let t0 = Date(timeIntervalSince1970: 1_795_970_000)
            var pages: [EntityPage] = []
            for idx in 1...30 {
                pages.append(
                    EntityPage(
                        id: "e_\(idx)",
                        kind: .character,
                        name: "角色\(idx)",
                        identity: "路人甲\(idx)",
                        updatedAt: t0.addingTimeInterval(TimeInterval(idx * 10))
                    )
                )
            }
            let lin = EntityPage(id: "e_lin", kind: .character, name: "林昭", identity: "书店主", updatedAt: t0)
            pages.insert(lin, at: 0)

            let leading = "【前情】幽灵前情角色顾寒舟昨日离开了京城。"
            let excerpt = "今日茶室内，林昭打开青铜匣，取出半张旧契。"
            let stage1Payload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: excerpt,
                leadingContext: leading,
                existingPages: pages,
                includeFacts: true
            )
            try expect(
                stage1Payload.mapping.entities.count == NarrativeConfig.EntityPromptQuota.byKind[.character, default: 30]
                    && stage1Payload.mapping.entities.shortID(for: lin.id) != nil,
                "Stage 1 现有实体候选清单应严格收敛至人物配额以内并优先保留本段出场实体"
            )

            let stage1Raw = """
            {
              "entities": [
                {"id": "", "kind": "character", "name": "顾寒舟", "identity": "京城旧客"},
                {"id": "", "kind": "artifact", "name": "青铜匣", "identity": "盛放旧契的匣子"}
              ],
              "facts": []
            }
            """
            let stage1Parsed = try EntityExtractor.parseEntitiesAndFacts(
                from: stage1Raw,
                excerpt: excerpt,
                nodeID: "sync_ground",
                existingPages: pages,
                idMapping: stage1Payload.mapping,
                now: t0
            )
            try expect(
                stage1Parsed.upserts.count == 1 && stage1Parsed.upserts.first?.name == "青铜匣",
                "Stage 1 必须拦截未出现在本段待提取正文（仅出现在前情参考或脑补）的新实体建档"
            )

            var events: [EpisodicEvent] = [
                EpisodicEvent(
                    id: "evt_old_lin",
                    title: "旧契失窃案",
                    scene: "茶室",
                    participantEntityIDs: [lin.id],
                    status: .ongoing,
                    nodeID: "root",
                    updatedAt: t0
                )
            ]
            for idx in 1...14 {
                events.append(
                    EpisodicEvent(
                        id: "evt_recent_\(idx)",
                        title: "无关支线\(idx)",
                        participantEntityIDs: ["e_\(idx)"],
                        status: .ongoing,
                        nodeID: "root",
                        updatedAt: t0.addingTimeInterval(TimeInterval(idx * 100))
                    )
                )
            }
            let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(
                excerpt: excerpt,
                knownEntities: pages,
                activeThreads: [],
                activeEvents: events
            )
            try expect(
                stage2Payload.mapping.entities.count == NarrativeConfig.EntityPromptQuota.byKind[.character, default: 30]
                    && stage2Payload.mapping.events.count == 12
                    && stage2Payload.mapping.events.shortID(for: "evt_old_lin") != nil,
                "Stage 2 应控制实体上限在人物配额内且把命中本段实体与场景的早期进行中事件优先排入前 12"
            )

            // 验证只读工具：高频分布采样、多词空格降级 BM25、模糊/异类实体与事件回退匹配。
            var repeatedLines = ["第1页开端：林昭初入茶馆。"]
            for idx in 2...12 {
                repeatedLines.append("第\(idx)段：林昭翻看泛黄卷宗第\(idx)页。")
            }
            repeatedLines.append("尾声：林昭终于找到半截青铜令牌。")
            let pageOne = repeatedLines.joined(separator: "\n")
            let futurePage = "未来章节：林昭飞升仙界。"
            let sameLoc = EntityPage(id: "loc_tea", kind: .location, name: "听雨阁（南区）", identity: "隐秘茶肆", updatedAt: t0)
            let sameLore = EntityPage(id: "lore_tea", kind: .lore, name: "听雨阁", aliases: ["茶肆旧盟"], identity: "江湖情报组织", updatedAt: t0.addingTimeInterval(10))
            let toolState = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: [lin.id: lin, sameLoc.id: sameLoc, sameLore.id: sameLore],
                threads: [
                    "th_tok": ProspectiveThread(
                        id: "th_tok",
                        goal: "查清青铜令牌出处",
                        activationCue: "青铜令牌",
                        state: .pending,
                        plantedAtNodeID: "root",
                        updatedAtNodeID: "root"
                    )
                ],
                episodicEvents: ["evt_old_lin": events[0]]
            )
            let toolCtx = NarrativeToolContext(
                pages: [pageOne, futurePage],
                causalLimit: (pageOne as NSString).length,
                materializedState: toolState
            )

            let freqGrep = NarrativeReadTools.execute(
                call: LLMToolCall(id: "tc1", functionName: NarrativeReadTools.grepManuscriptName, arguments: #"{"pattern":"林昭"}"#),
                context: toolCtx
            )
            let invalidRegexGrep = NarrativeReadTools.execute(
                call: LLMToolCall(id: "tc1b", functionName: NarrativeReadTools.grepManuscriptName, arguments: #"{"pattern":"[unclosed","regex":true}"#),
                context: toolCtx
            )
            let multiTermGrep = NarrativeReadTools.execute(
                call: LLMToolCall(id: "tc2", functionName: NarrativeReadTools.grepManuscriptName, arguments: #"{"query":"茶馆 青铜令牌"}"#),
                context: toolCtx
            )
            let fuzzyEntityRead = NarrativeReadTools.execute(
                call: LLMToolCall(id: "tc3", functionName: NarrativeReadTools.readEntityPageName, arguments: #"{"name":"听雨阁"}"#),
                context: toolCtx
            )
            let eventFallbackRead = NarrativeReadTools.execute(
                call: LLMToolCall(id: "tc4", functionName: NarrativeReadTools.readEntityPageName, arguments: #"{"entity_id":"旧契失窃案"}"#),
                context: toolCtx
            )
            try expect(freqGrep.output.contains("共命中 13 处"), "freqGrep 应汇报共命中 13 处")
            try expect(freqGrep.output.contains("第1页开端"), "freqGrep 应覆盖早段开端")
            try expect(freqGrep.output.contains("青铜令牌"), "freqGrep 应覆盖尾段青铜令牌")
            try expect(!freqGrep.output.contains("仙界"), "freqGrep 严守因果截断")
            try expect(invalidRegexGrep.output.contains("语法无效"), "无效正则应返回显式错误")
            try expect(multiTermGrep.output.contains("BM25相关段落"), "多词检索应降级 BM25")
            try expect(multiTermGrep.output.contains("青铜令牌"), "BM25 降级应命中青铜令牌")
            try expect(fuzzyEntityRead.output.contains("江湖情报组织"), "同名异类实体应包含 lore 档案")
            try expect(fuzzyEntityRead.output.contains("隐秘茶肆"), "同名异类实体应包含 location 档案")
            try expect(eventFallbackRead.output.contains("旧契失窃案"), "实体未命中时应兜底返回事件")

            let segmentedWords = ManuscriptIndex.tokenize("林昭在城隍庙找到青铜令牌")
            let segmentedSentences = EntityResolver.splitSentences("核心性格冷静。他低声道：“你敢么？”说罢起身离开。")
            let denseIndexState = NarrativeSnapshot(
                atNodeID: "root",
                pathNodeIDs: ["root"],
                entityPages: Dictionary(uniqueKeysWithValues: (1...90).map { idx in
                    let longBio = String(repeating: "旧案追踪线索详情第\(idx)段。", count: 8)
                    return ("idx_\(idx)", EntityPage(id: "idx_\(idx)", kind: .character, name: "甲\(idx)", summary: longBio, updatedAt: t0.addingTimeInterval(TimeInterval(idx))))
                }),
                threads: [
                    "th_keep": ProspectiveThread(
                        id: "th_keep",
                        goal: "城隍庙地下暗门尚未开启",
                        state: .ready,
                        plantedAtNodeID: "root",
                        updatedAtNodeID: "root",
                        updatedAt: t0
                    )
                ]
            )
            let boundedIndex = denseIndexState.bookIndexLines(maxLines: 80)
            let chineseQueryRecall = ManuscriptIndex.recallHistoricalExcerpts(
                fullManuscript: "第一章：老城隍庙的青铜香炉底座刻着一道暗门机关。\n\n第五章：街上行人匆匆走过。",
                activeWindowText: "街上行人匆匆走过。",
                queryTerms: [],
                instructionText: "请紧接写他去城隍庙找暗门机关",
                maxResults: 2,
                maxTokens: 300
            )
            try expect(segmentedWords.contains("城隍庙"), "中文分词应包含「城隍庙」(actual=\(segmentedWords))")
            try expect(!segmentedWords.contains("庙找"), "中文分词不应产生跨词伪 bigram「庙找」")
            try expect(segmentedSentences.count >= 2, "断句应至少切分出 2 句 (actual=\(segmentedSentences.count))")
            try expectEqual(boundedIndex.count, 80, "目录索引应严格限制为 80 行")
            try expect(boundedIndex.contains(where: { $0.contains("城隍庙地下暗门尚未开启") }), "目录索引应为未决伏笔预留名额")
            try expect(boundedIndex.allSatisfy { $0.count <= 95 }, "目录索引单行长度应 <= 95")
            try expect(chineseQueryRecall.contains(where: { $0.text.contains("青铜香炉") }), "中文查询应召回包含青铜香炉的早期段落")

            return "抽取端 20 实体上限 + grounding + 事件相关性排序 + 工具加固 ok"
        }

        // 验证世界更新去重/规范槽位时间线覆写、ACTOR changed 门控、终态整理不叠加剧情线，以及角色扮演走向重构。
        check("narrative.worldUpdateHygieneAndRoleplayChoices") {
            let t0 = Date(timeIntervalSince1970: 1_796_500_000)

            // 1. 属性同义归一、同一 slotKey 时间线覆写与瞬时动作拦截
            try expect(
                WorldFactEvent.canonicalAttribute("当前位置") == "location"
                    && WorldFactEvent.canonicalAttribute("所在") == "location"
                    && WorldFactEvent.canonicalAttribute("短期目标") == "goal"
                    && WorldFactEvent.canonicalAttribute("眼下状态") == "status"
                    && WorldFactEvent.canonicalAttribute("对沈清秋") == "relation:沈清秋"
                    && WorldFactEvent.canonicalAttribute("归属") == FactAttribute.Key.owner
                    && WorldFactEvent.canonicalAttribute("行动") == nil
                    && WorldFactEvent.canonicalAttribute("action") == nil,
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
            let shen = EntityPage(
                id: "c_shen",
                kind: .character,
                name: "沈清秋",
                summary: "城府较深，说话留三分余地",
                identity: "茶室掌柜",
                updatedAt: t0.addingTimeInterval(5)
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
            let existingEvent = EpisodicEvent(
                id: "evt_teahouse",
                title: "茶室叙旧",
                arcTitle: "雾港线",
                scene: "城西茶室",
                participantEntityIDs: [lin.id, shen.id],
                cause: "雨夜相约歇脚。",
                development: "两人核对近日账目。",
                status: .ongoing,
                nodeID: "n1",
                updatedAt: t0
            )

            var state = NarrativeSnapshot(
                atNodeID: "n2",
                pathNodeIDs: ["root", "n1", "n2"],
                entityPages: [lin.id: lin, shen.id: shen],
                episodicEvents: [existingEvent.id: existingEvent]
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

            // 1b. 遗留的瞬时脏事实应可通过 isRetracted 撤回，不被 canonicalAttribute 误拦截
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

            // 2. 完整现状投喂与 ACTOR changed 门控与快照替换去重与 negated_fact_ids 撤回
            let goalFact = WorldFactEvent(
                id: "f_goal_1",
                entityID: lin.id,
                attribute: "goal",
                value: "去老码头查铜牌",
                nodeID: "n1",
                createdAt: t0
            )
            let factsByEntity = [lin.id: (state.facts(for: lin.id) + [goalFact])]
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

            // 3. 实时冷同步 negated_fact_ids + 拦截瞬时动作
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

            // 4. 终态实体整理 Pass：清理重复与过期近况，且严格不触碰 episodicEvents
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

            // 5. 剧情走向重构：接入全局预设、在场人设与 POV 盲区，去除博弈阴谋诱导词
            var choiceState = state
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

            return "世界更新规范覆写 + 终态防叠加整理 + 角色扮演剧情走向 ok"
        }

        // 验证重置本书状态清空叙事设定、剧情、规则、对话与定位状态，完整保留正文与章节。
        check("narrative.resetBookStatePreservesManuscript") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("reset-book-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let projectID = "reset-book-\(UUID().uuidString)"
            let chapter = Chapter(title: "第一章", location: 0)
            let dirtyPayload = ProjectPayload(
                manuscript: "第一章 雨夜。\n\n林昭推门而入。",
                chapters: [chapter],
                messages: [ChatMessage(role: .user, content: "续写")],
                continuationAnchor: 5,
                sceneBoundaryOffset: 4,
                composerDraft: "草稿",
                requestSnapshots: [RequestSnapshot(modelId: "m1")]
            )
            let session = ProjectSession(
                project: Project(id: projectID, title: "重置测试"),
                payload: dirtyPayload,
                store: files
            )
            let sampleEntity = EntityPage(id: "e_lin", kind: .character, name: "林昭", summary: "谨慎")
            _ = try session.commitNarrativeDelta(
                PlotNodeDelta(
                    entityPageUpserts: [sampleEntity]
                ),
                summary: "初始化设定"
            )

            session.resetBookState()

            let resetState = session.ensureNarrativeState().currentState()
            try expect(
                session.manuscript == "第一章 雨夜。\n\n林昭推门而入。"
                    && session.payload.chapters == [chapter]
                    && resetState.entityPages.isEmpty
                    && resetState.activeFacts.isEmpty
                    && session.payload.messages.isEmpty
                    && session.styleTemplate.isEmpty
                    && session.payload.requestSnapshots.isEmpty
                    && session.payload.continuationAnchor == nil
                    && session.payload.sceneBoundaryOffset == nil
                    && session.payload.composerDraft.isEmpty,
                "重置本书应保留正文与章节，并彻底清空档案、剧情、世界书与对话状态"
            )
            return "重置本书状态（保留正文）ok"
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
                    && settings.aiFlavorRules.contains("去AI味约束")
                    && !settings.aiFlavorRules.contains("多用短句"),
                "默认去 AI 味规则应预置 5 条规范并去掉与断句规则冲突的短句引导"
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

            try expect(
                shortPrompt.frozenSystemPrefix == longPrompt.frozenSystemPrefix
                    && !longPrompt.frozenSystemPrefix.contains("质心独家标记片段")
                    && shortTail.contains("质心独家标记片段")
                    && !longTail.contains("质心独家标记片段")
                    && longTail.contains("【本轮执行预设】")
                    && longTail.contains("保持冷静现实主义。")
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
