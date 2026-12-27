import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreNarrativeSync", .tags(.narrative))
struct CoreNarrativeSyncTests {

    @Test("短编号与 NEW: 映射、反向别名回填、泛称过滤与带引号引用放行")
    func entityResolutionAndShortIDs() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_200_000)
        let lin = EntityPage(
            id: "char_lin_real",
            kind: .character,
            name: "林昭",
            aliases: ["阿昭"],
            identity: "雾港旧书店掌柜",
            updatedAt: t0
        )
        let chenOld = EntityPage(
            id: "char_chen_real",
            kind: .character,
            name: "老陈",
            identity: "码头船夫",
            updatedAt: t0.addingTimeInterval(-10)
        )
        let loreSect = EntityPage(
            id: "lore_qingyun",
            kind: .lore,
            name: "青云宗",
            summary: "以剑入道",
            identity: "修真宗门",
            updatedAt: t0
        )
        let ongoingEvent = EpisodicEvent(
            id: "evt_dock_meeting",
            title: "雾港夜谈",
            arcTitle: "南疆线",
            scene: "老码头",
            participantEntityIDs: [lin.id],
            cause: "接到密信赶赴码头。",
            development: "两人在雨棚下碰头。",
            status: .ongoing,
            nodeID: "root",
            updatedAt: t0
        )

        let excerpt1 = "雨棚下，林昭把铜牌递给沈清秋，陈远山（老陈）在旁望风；旁边一个黑衣人冷眼看着。"
        let payload = DeltaExtractor.buildExtractionPayload(
            excerpt: excerpt1,
            leadingContext: "夜色沉沉，码头钟声刚歇。",
            knownEntities: [lin, chenOld, loreSect],
            activeThreads: [],
            activeEvents: [ongoingEvent]
        )
        let linShort = try #require(payload.mapping.entities.shortID(for: lin.id))
        let evtShort = try #require(payload.mapping.events.shortID(for: ongoingEvent.id))

        let rawDelta1 = """
        {
          "new_entities": [
            {"name": "沈清秋", "kind": "character", "identity": "南疆暗探", "aliases": ["沈姑娘", "黑衣人"], "quote": "沈清秋"},
            {"name": "陈远山", "kind": "character", "identity": "老舵手", "aliases": ["老陈"], "quote": "陈远山"},
            {"name": "黑衣人", "kind": "character", "identity": "不明刺客", "quote": "黑衣人"}
          ],
          "facts": [
            {"entity_id": "\(linShort)", "attribute": "possession", "value": "已转交铜牌", "quote": "「林昭把铜牌递给沈清秋」"},
            {"entity_id": "NEW:沈清秋", "attribute": "possession", "value": "取得铜牌", "quote": "林昭把铜牌递给沈清秋"},
            {"entity_id": "ghost_unknown_id", "attribute": "location", "value": "虚空"}
          ],
          "beliefs": [
            {"character_id": "NEW:沈清秋", "topic": "铜牌交接", "believed_truth": "确认林昭可信", "knows_secret": true, "quote": "林昭把铜牌递给沈清秋"}
          ],
          "events": [
            {"id": "\(evtShort)", "title": "雾港夜谈", "participants": ["\(linShort)", "NEW:沈清秋"], "development": "林昭当面交出铜牌。", "outcome": "双方达成临时同盟。", "status": "resolved", "quote": "林昭把铜牌递给沈清秋"}
          ],
          "threads": []
        }
        """
        let parsed1 = try DeltaExtractor.parseDelta(
            from: rawDelta1,
            excerpt: excerpt1,
            nodeID: "n_sync_1",
            knownEntities: [lin, chenOld, loreSect],
            activeEvents: [ongoingEvent],
            idMapping: payload.mapping,
            now: t0.addingTimeInterval(30)
        )
        let shenCreated = try #require(parsed1.delta.entityPageUpserts.first { $0.name == "沈清秋" })
        let chenMerged = try #require(parsed1.delta.entityPageUpserts.first { $0.id == chenOld.id })
        #expect(!shenCreated.aliases.contains("黑衣人"))
        #expect(chenMerged.aliases.contains("陈远山"))
        #expect(parsed1.delta.entityPageUpserts.count == 2)
        #expect(!parsed1.delta.entityPageUpserts.contains(where: { $0.name == "黑衣人" }))
        #expect(parsed1.delta.factEvents.count == 2)
        #expect(parsed1.delta.factEvents.contains(where: { $0.entityID == lin.id && $0.value == "已转交铜牌" }))
        #expect(parsed1.delta.factEvents.contains(where: { $0.entityID == shenCreated.id && $0.value == "取得铜牌" }))
        #expect(parsed1.delta.epistemicBeliefs.first?.characterID == shenCreated.id)
        #expect(parsed1.delta.episodicEvents.first?.id == ongoingEvent.id)
        #expect(parsed1.delta.episodicEvents.first?.participantEntityIDs == [lin.id, shenCreated.id])

        // 归约器应句级追加事件进展而不覆盖既有因果字段。
        var state = NarrativeSnapshot(
            atNodeID: "root",
            pathNodeIDs: ["root"],
            entityPages: [lin.id: lin, chenOld.id: chenOld, loreSect.id: loreSect],
            episodicEvents: [ongoingEvent.id: ongoingEvent]
        )
        StateReducer.apply(delta: parsed1.delta, nodeID: "n_sync_1", to: &state)
        let updatedEvent = try #require(state.episodicEvents[ongoingEvent.id])
        #expect(updatedEvent.cause.contains("接到密信赶赴码头"))
        #expect(updatedEvent.development.contains("两人在雨棚下碰头"))
        #expect(updatedEvent.development.contains("林昭当面交出铜牌"))
        #expect(updatedEvent.outcome == "双方达成临时同盟。")
    }

    @Test("NarrativeState 同步偏移位置 Codable 往返")
    func syncedManuscriptOffsetRoundTrip() throws {
        var ws = NarrativeState()
        ws.syncedManuscriptUTF16Offset = 128
        let decoded = try JSONDecoder().decode(NarrativeState.self, from: JSONEncoder().encode(ws))
        #expect(decoded.syncedManuscriptUTF16Offset == 128)
    }

    @Test("归约器孤儿防线、跨类不覆盖与共享别名歧义保护")
    func reducerOrphanAndCrossKindGuards() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_200_000)
        let loreSect = EntityPage(id: "lore_qingyun", kind: .lore, name: "青云宗", summary: "以剑入道", identity: "修真宗门", updatedAt: t0)
        var state = NarrativeSnapshot(atNodeID: "root", pathNodeIDs: ["root"], entityPages: [loreSect.id: loreSect])
        StateReducer.apply(
            delta: PlotNodeDelta(
                factEvents: [WorldFactEvent(entityID: "missing_entity_should_drop", attribute: "location", value: "幽灵客栈", nodeID: "n1")],
                epistemicBeliefs: [EpistemicBelief(characterID: "missing_char_should_drop", topic: "秘密", believedTruth: "不应入库", knowsSecret: true, updatedAtNodeID: "n1")]
            ),
            nodeID: "n1",
            to: &state
        )
        #expect(state.entityPages["missing_entity_should_drop"] == nil)
        #expect(state.entityPages["missing_char_should_drop"] == nil)

        let entityPayload = EntityExtractor.buildExtractionPayload(manuscriptTail: "一行人走进青云宗山门。", existingPages: [loreSect])
        let raw = #"{"entities":[{"id":"","kind":"location","name":"青云宗","identity":"东域高山道观群","summary":"石阶九百级"}]}"#
        let parsed = try EntityExtractor.parseEntities(from: raw, existingPages: [loreSect], idMapping: entityPayload.mapping)
        #expect(parsed.added == 1)
        #expect(parsed.updated == 0)
        #expect(parsed.upserts.first?.kind == .location)
        #expect(parsed.upserts.first?.id != loreSect.id)

        let ambA = EntityPage(id: "c_a", kind: .character, name: "张三", aliases: ["铁剑"])
        let ambB = EntityPage(id: "c_b", kind: .character, name: "李四", aliases: ["铁剑"])
        let lookup = EntityResolver.EntityLookupIndex(pages: [ambA, ambB])
        if case .ambiguous(let hits) = lookup.resolve(name: "铁剑", expectedKind: .character) {
            #expect(hits.count == 2)
        } else {
            Issue.record("多候选共享别名必须触发歧义保护")
        }
    }

    @Test("Stage 1/2 候选配额、grounding 门控与事件相关性排序")
    func extractionBoundsAndGrounding() throws {
        let t0 = Date(timeIntervalSince1970: 1_795_970_000)
        var pages = (1...30).map { idx in
            EntityPage(id: "e_\(idx)", kind: .character, name: "角色\(idx)", identity: "路人甲\(idx)", updatedAt: t0.addingTimeInterval(TimeInterval(idx * 10)))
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
        #expect(stage1Payload.mapping.entities.count == NarrativeConfig.EntityPromptQuota.byKind[.character, default: 30])
        #expect(stage1Payload.mapping.entities.shortID(for: lin.id) != nil)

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
        #expect(stage1Parsed.upserts.count == 1)
        #expect(stage1Parsed.upserts.first?.name == "青铜匣")

        var events = [
            EpisodicEvent(id: "evt_old_lin", title: "旧契失窃案", scene: "茶室", participantEntityIDs: [lin.id], status: .ongoing, nodeID: "root", updatedAt: t0)
        ]
        for idx in 1...14 {
            events.append(EpisodicEvent(id: "evt_recent_\(idx)", title: "无关支线\(idx)", participantEntityIDs: ["e_\(idx)"], status: .ongoing, nodeID: "root", updatedAt: t0.addingTimeInterval(TimeInterval(idx * 100))))
        }
        let stage2Payload = DeltaExtractor.buildPlotExtractionPayload(excerpt: excerpt, knownEntities: pages, activeThreads: [], activeEvents: events)
        #expect(stage2Payload.mapping.entities.count == NarrativeConfig.EntityPromptQuota.byKind[.character, default: 30])
        #expect(stage2Payload.mapping.events.count == 12)
        #expect(stage2Payload.mapping.events.shortID(for: "evt_old_lin") != nil)
    }

    @Test("AnchorExtractor 与 ProseStyleLinter 采纳正文体检")
    func anchorAndStyleLint() {
        let lin = EntityPage(id: "c_lin", kind: .character, name: "林昭", identity: "守码头人")
        let draft = "林昭走上栈桥时，檐角冷雨顺着帽檐滴落。他仿佛某种宿命般不由得停住，面前这个旧木箱不是铁锁，而是青铜暗扣——这一切令他迟疑。"
        var index = AnchorIndex()
        AnchorExtractor.appendPage(draft, pageIndex: 0, baseUTF16Offset: 0, knownEntities: [lin], to: &index)
        let entities = index.anchors.compactMap(\.canonicalEntityID)
        #expect(entities == ["c_lin"])

        let lint = ProseStyleLinter.lint(draft)
        #expect(!lint.flaggedSpans.isEmpty)
    }

    @Test("文风检查器检出旁白连续裸代词、豁免对白并支持分语域阈值")
    func proseStyleLinterBarePronounAndProfiles() {
        let prose = "“他推门而出，他冷笑一声。”\n他站在廊下，他回头看了一眼。她按下灯扣，她没有出声。"
        let denseReport = ProseStyleLinter.lint(
            prose,
            thresholds: StyleLintThresholds(
                hollowPronounsPer1K: 100,
                demonstrativeClutterPer1K: 100,
                contrastiveNegationPer1K: 100,
                narrationEmDashPer1K: 100,
                barePronounChainPer1K: 1.0,
                minimumNarrationChars: 10
            )
        )
        #expect((denseReport.metricsPer1KChars["bare_pronoun_chain"] ?? 0) > 1.0)
        #expect(!denseReport.flaggedSpans.contains { $0.quote.contains("冷笑") })
        #expect(StyleLintProfile.webFiction.thresholds.demonstrativeClutterPer1K > StyleLintProfile.literary.thresholds.demonstrativeClutterPer1K)
    }

    @Test("候选去重响应解析校验索引边界并映射合法合并建议")
    func dedupeResponseParsing() {
        let dedupeRaw = """
        {"resolutions":[
          {"id":0,"duplicate_candidate_id":0,"merge_with_new_id":-1,"canonical_name":"","aliases":["小张"]},
          {"id":1,"duplicate_candidate_id":-1,"merge_with_new_id":-1,"canonical_name":"","aliases":[]}
        ]}
        """
        let suggestions = EntityResolver.parseDedupeResponse(
            from: dedupeRaw,
            candidateIDs: ["new_0", "new_1"],
            existingIDs: ["exist_0"]
        )
        let invalid = EntityResolver.parseDedupeResponse(
            from: #"{"resolutions":[{"id":0,"duplicate_candidate_id":99,"merge_with_new_id":-1}]}"#,
            candidateIDs: ["new_0"],
            existingIDs: ["exist_0"]
        )
        #expect(suggestions?.count == 1)
        #expect(suggestions?.first?.sourceID == "new_0")
        #expect(suggestions?.first?.targetID == "exist_0")
        #expect(invalid == nil)
    }

    @Test("错标短编号拒合并、延续事件不改标题、subjective_insert 隔离与 EntityMergeDirective 重放")
    func extractionAntiConfusionAndMergeReplay() throws {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let linYu = EntityPage(
            id: "char_lin_yu",
            kind: .character,
            name: "林清羽",
            aliases: ["清羽"],
            identity: "青云门大弟子",
            isLocked: true,
            updatedAt: t0
        )
        let linHan = EntityPage(
            id: "char_lin_han",
            kind: .character,
            name: "林清寒",
            aliases: [],
            identity: "青云门二弟子",
            updatedAt: t0
        )
        let mapping = EntityResolver.ExtractionIDMapping.build(entities: [linYu, linHan])
        let linYuShort = try #require(mapping.entities.shortID(for: linYu.id))

        let mislabeledRaw = """
        {"entities":[{"id":"\(linYuShort)","changed":true,"kind":"character","name":"林清寒","aliases":["师兄"],"identity":"独自守在山门外"}]}
        """
        let parsedEntities = try EntityExtractor.parseEntities(
            from: mislabeledRaw,
            existingPages: [linYu, linHan],
            idMapping: mapping,
            groundingText: "林清寒独自守在山门外。",
            now: t0.addingTimeInterval(10)
        )
        #expect(!parsedEntities.upserts.contains(where: { $0.id == linYu.id }))
        #expect(parsedEntities.upserts.first?.id == linHan.id)
        #expect(!(parsedEntities.upserts.first?.aliases.contains("师兄") ?? true))

        let oldEvent = EpisodicEvent(
            id: "evt_inn_ambush",
            title: "客栈遇刺",
            participantEntityIDs: [linYu.id],
            status: .ongoing,
            firstSeenUTF16Offset: 100,
            nodeID: "root",
            updatedAt: t0
        )
        let evMapping = EntityResolver.ExtractionIDMapping.build(entities: [linYu, linHan], events: [oldEvent])
        let evShort = try #require(evMapping.events.shortID(for: oldEvent.id))
        let eventRaw = """
        {"events":[{"id":"\(evShort)","title":"夜探藏书阁","participants":["\(linYuShort)"],"development":"林清羽追查刺客线索","status":"ongoing","quote":"林清羽追查刺客线索"}]}
        """
        let eventParsed = try DeltaExtractor.parsePlotDelta(
            from: eventRaw,
            excerpt: "林清羽追查刺客线索。",
            nodeID: "n_evt",
            knownEntities: [linYu, linHan],
            activeEvents: [oldEvent],
            idMapping: evMapping,
            now: t0.addingTimeInterval(20)
        )
        #expect(eventParsed.delta.episodicEvents.first?.id == oldEvent.id)
        #expect(eventParsed.delta.episodicEvents.first?.title == "客栈遇刺")

        let dreamRaw = """
        {"facts":[{"entity_id":"\(linYuShort)","attribute":"location","value":"梦中荒原","quote":"他梦见自己站在荒原上"}],"events":[{"title":"梦境遇袭","participants":["\(linYuShort)"],"development":"梦中被黑影追杀","status":"ongoing","quote":"他梦见自己站在荒原上"}],"scene_transition":{"shifted":true,"previous_layer":"subjective_insert","time_anchor":"子时","neutral_bridge":"回忆旧事"}}
        """
        let dreamParsed = try DeltaExtractor.parseDelta(
            from: dreamRaw,
            excerpt: "他梦见自己站在荒原上。",
            nodeID: "n_dream",
            knownEntities: [linYu, linHan],
            idMapping: evMapping,
            now: t0.addingTimeInterval(30)
        )
        #expect(dreamParsed.delta.factEvents.isEmpty)
        #expect(dreamParsed.delta.episodicEvents.isEmpty)

        var ws = NarrativeState()
        let dup = EntityPage(id: "char_dup", kind: .character, name: "清寒师兄", identity: "守门弟子", updatedAt: t0)
        let setupDelta = PlotNodeDelta(
            entityPageUpserts: [linYu, linHan, dup],
            factEvents: [WorldFactEvent(id: "f_dup_loc", entityID: dup.id, attribute: "location", value: "山门", nodeID: "n_setup", createdAt: t0)]
        )
        try ws.storyGraph.appendNode(PlotNode(id: "n_setup", parentID: ws.storyGraph.headNodeID, summary: "建档", delta: setupDelta))
        ws.applyLedgerDelta(setupDelta, sourceNodeID: "n_setup")

        let lockedAttempt = PlotNodeDelta(
            entityPageReplacements: [EntityPage(id: linYu.id, kind: .character, name: "林清羽", identity: "被篡改", isLocked: true, updatedAt: t0.addingTimeInterval(40))]
        )
        ws.applyLedgerDelta(lockedAttempt, sourceNodeID: "n_lock_test")
        #expect(ws.entityPages[linYu.id]?.identity == "青云门大弟子")

        let mergeDelta = PlotNodeDelta(
            entityMerges: [EntityMergeDirective(sourceID: dup.id, targetID: linHan.id, extraAliases: ["清寒"])]
        )
        try ws.storyGraph.appendNode(PlotNode(id: "n_merge", parentID: "n_setup", summary: "合并重复实体", delta: mergeDelta))
        ws.applyLedgerDelta(mergeDelta, sourceNodeID: "n_merge")
        let replayed = try ws.storyGraph.replay(to: "n_merge")
        #expect(replayed.entityPages[dup.id] == nil)
        #expect(replayed.entityPages[linHan.id]?.aliases.contains("清寒") == true)
        #expect(replayed.facts(for: linHan.id).contains(where: { $0.attribute == "location" && $0.value == "山门" }))
    }

    @Test("提示词注册表动态覆盖全部实体类型与事实属性规范键")
    func promptRegistryCoversEntityKindsAndFactAttributes() {
        let deltaPrompt = NarrativePromptRegistry.deltaExtractionSystemPrompt
        let entityPrompt = NarrativePromptRegistry.entityExtractionSystemPrompt(includeFacts: true)

        for kind in EntityKind.allCases {
            #expect(NarrativePromptRegistry.entityKindPattern.contains(kind.rawValue))
            #expect(deltaPrompt.contains("`\(kind.rawValue)`"))
            #expect(entityPrompt.contains("`\(kind.rawValue)`"))
        }

        let coreKeys: [String] = [
            FactAttribute.Key.location,
            FactAttribute.Key.possession,
            FactAttribute.Key.condition,
            FactAttribute.Key.goal,
            FactAttribute.Key.status,
            FactAttribute.Key.relation,
            FactAttribute.Key.layout,
            FactAttribute.Key.atmosphere,
            FactAttribute.Key.access,
            FactAttribute.Key.owner,
            FactAttribute.Key.capability,
            FactAttribute.Key.cost,
            FactAttribute.Key.rule,
            FactAttribute.Key.faction,
            FactAttribute.Key.history,
            FactAttribute.Key.exception,
        ]

        for key in coreKeys {
            #expect(deltaPrompt.contains("`\(key)`"))
            #expect(entityPrompt.contains("`\(key)`"))
            #expect(NarrativePromptRegistry.allCanonicalFactAttributeKeys.contains(key))
        }
    }

    @Test("提示词注册表的属性白名单与 FactAttribute 描述表保持一致")
    func promptRegistryWhitelistMatchesFactAttributeDescriptors() {
        let descriptorKeys = Set(FactAttribute.descriptors.map(\.key))
        let registryKeys = Set(NarrativePromptRegistry.allCanonicalFactAttributeKeys)
        #expect(registryKeys.isSubset(of: descriptorKeys))

        for kind in EntityKind.allCases {
            let prompt = NarrativePromptRegistry.entityExtractionSystemPrompt(
                targetKind: kind,
                includeFacts: true
            )
            #expect(prompt.contains(kind.rawValue))
            #expect(prompt.contains(kind.displayName))
            for key in NarrativePromptRegistry.canonicalFactAttributeKeys(for: kind) {
                #expect(prompt.contains("`\(key)`"))
            }
        }

        #expect(
            NarrativePromptRegistry.entityExtractionSystemPrompt()
                .contains(NarrativePromptRegistry.entityKindDescriptions)
        )
        #expect(!NarrativePromptRegistry.plotExtractionSystemPrompt.isEmpty)
        #expect(!NarrativePromptRegistry.consolidationSystemPrompt.isEmpty)
    }
}
