import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreNarrativeSync")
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
}
