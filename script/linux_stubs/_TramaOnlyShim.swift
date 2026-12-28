import CoreContextKit
import CoreNarrativeKit
import Foundation

struct PlotTimelineLayout {
    struct Row: Identifiable {
        let id: String
        let node: PlotNode
        let isHead: Bool
        let isFirst: Bool
        let isLast: Bool
        let parentSummary: String?
    }
    let rows: [Row]
    let totalNodeCount: Int
    static func build(graph: StoryGraph) -> PlotTimelineLayout {
        PlotTimelineLayout(rows: [], totalNodeCount: graph.nodes.count)
    }
}

@MainActor
enum WorldAuditTools {
    nonisolated static func canSyncLatestFact(
        for finding: MemoryFinding,
        workspace: NarrativeState,
        depthByNodeID: [String: Int]? = nil
    ) -> Bool {
        false
    }
}

enum StyleTemplateDraftSync: Equatable {
    case adoptExternal, keepDraft
    static func decision(draft: String, baseline: String) -> Self { .adoptExternal }
}
