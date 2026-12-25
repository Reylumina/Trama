import Foundation

/// 抽取与解析阶段共享的活跃叙事账本视图，避免在同步流程中重复排序与分组。
public struct NarrativeExtractionSnapshot {
    public let knownEntities: [EntityPage]
    public let factsByEntity: [String: [WorldFactEvent]]
    public let beliefsByCharacter: [String: [EpistemicBelief]]
    public let activeThreads: [ProspectiveThread]
    public let activeEvents: [EpisodicEvent]
    public let recentResolvedEvents: [EpisodicEvent]
}

extension NarrativeSnapshot {
    public func extractionSnapshot(recentResolvedLimit: Int = 4) -> NarrativeExtractionSnapshot {
        let sortedEvents = sortedEpisodicEvents()
        return NarrativeExtractionSnapshot(
            knownEntities: entityPages.values.sorted { $0.id < $1.id },
            factsByEntity: Dictionary(
                grouping: activeFacts.values.filter { !$0.isRetracted },
                by: \.entityID
            ),
            beliefsByCharacter: Dictionary(
                grouping: epistemicBeliefs.values.filter { !$0.isRetracted },
                by: \.characterID
            ),
            activeThreads: threads.values
                .filter { !$0.state.isTerminal }
                .sorted { $0.id < $1.id },
            activeEvents: sortedEvents.filter { $0.status == .ongoing },
            recentResolvedEvents: Array(
                sortedEvents.filter { $0.status == .resolved }.prefix(recentResolvedLimit)
            )
        )
    }
}

extension NarrativeState {
    public func extractionSnapshot(recentResolvedLimit: Int = 4) -> NarrativeExtractionSnapshot {
        currentState().extractionSnapshot(recentResolvedLimit: recentResolvedLimit)
    }
}
