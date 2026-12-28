import CoreLLMKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension StoryChoicePlanner {
    /// 按需规划下一步 2-3 个剧情分支选项（不修改任何账本，仅返回候选方案供作者抉择）。
    @MainActor
    static func suggestNextChoices(
        session: ProjectSession,
        store: AppStore,
        desiredCount: Int = 3,
        excludedTitles: [String] = [],
        preferredAxes: [StoryDirectionAxis] = []
    ) async throws -> [StoryChoice] {
        let requestContext = try WorldRequestContext.make(store: store)
        let workspace = session.narrative.ensureState()
        let state = workspace.currentState()
        let tailSource = session.readManuscriptTail(maxUTF16: 3_000)
        let tail = UTF16Boundary.codePointTail(tailSource, limit: 2_500)
        let enabledUniverses = store.settings.enabledUniverseEntries(
            for: session.enabledUniverseEntryIDs
        )
        let recentUserIntents = session.conversation.messages
            .filter { $0.role == .user }
            .suffix(2)
            .map(\.content)
        let planningContext = StoryPlanningContext(
            globalPreset: store.settings.globalPreset,
            skills: store.settings.skills,
            universes: enabledUniverses,
            povCharacterID: workspace.activePOVCharacterID,
            recentUserIntents: recentUserIntents,
            excludedTitles: excludedTitles,
            preferredAxes: preferredAxes
        )
        let messages = buildPlanningMessages(
            state: state,
            manuscriptTail: tail,
            desiredCount: desiredCount,
            context: planningContext
        )
        let request = WorldRequestContext.request(
            provider: requestContext.provider,
            messages: messages,
            failOnLength: true,
            thinkingIntent: .disabled,
            temperature: recommendedTemperature,
            maxTokens: 2_048,
            responseFormat: responseFormat
        )
        let raw = try await WorldRequestContext.completeWithBackoff(
            client: requestContext.client,
            request: request
        )
        return try parseChoices(from: raw, limit: desiredCount)
    }
}
