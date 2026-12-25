import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreNarrativeKitTests")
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
}
