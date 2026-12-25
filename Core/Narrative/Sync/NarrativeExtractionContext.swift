import Foundation

/// 抽取与解析阶段共享的活跃叙事账本视图，避免在同步流程中重复排序与分组。
struct NarrativeExtractionSnapshot {
    let knownEntities: [EntityPage]
    let factsByEntity: [String: [WorldFactEvent]]
    let beliefsByCharacter: [String: [EpistemicBelief]]
    let activeThreads: [ProspectiveThread]
    let activeEvents: [EpisodicEvent]
    let recentResolvedEvents: [EpisodicEvent]
}

extension NarrativeSnapshot {
    func extractionSnapshot(recentResolvedLimit: Int = 4) -> NarrativeExtractionSnapshot {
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
    func extractionSnapshot(recentResolvedLimit: Int = 4) -> NarrativeExtractionSnapshot {
        currentState().extractionSnapshot(recentResolvedLimit: recentResolvedLimit)
    }
}
