import CoreContextKit
import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension EntityExtractor {

    @MainActor
    static func refreshEntities(
        from text: String,
        session: ProjectSession,
        store: AppStore,
        targetKind: EntityKind? = nil
    ) async throws -> (added: Int, updated: Int) {
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)
        return try await NarrativeSyncGate.shared.withLock(projectID: session.project.id) {
            let snapshot = session.ensureNarrativeState().extractionSnapshot()
            let excerpt = PromptComposer.codePointTail(text, limit: 6_000)
            let extractionPayload = buildExtractionPayload(
                manuscriptTail: excerpt,
                existingPages: snapshot.knownEntities,
                existingFactsByEntity: snapshot.factsByEntity,
                targetKind: targetKind
            )
            let raw = try await context.completeStructured(extractionPayload.messages)
            try Task.checkCancellation()

            let latestPages = Array(
                session.ensureNarrativeState()
                    .currentState()
                    .entityPages
                    .values
            )
            let parsed = try parseEntities(
                from: raw,
                existingPages: latestPages,
                targetKind: targetKind,
                idMapping: extractionPayload.mapping,
                groundingText: excerpt
            )
            if !parsed.upserts.isEmpty {
                _ = try session.commitNarrativeDelta(
                    PlotNodeDelta(entityPageUpserts: parsed.upserts),
                    summary: "更新档案"
                )
            }
            return (parsed.added, parsed.updated)
        }
    }
}
