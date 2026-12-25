import Foundation
import CoreNarrativeKit

/// 离线记忆审计工作流（不阻塞续写热路径）。
@MainActor
enum MemoryAuditWorkflow {

    // MARK: - 离线记忆审计

    static func runOfflineMemoryAuditAsync(
        session: ProjectSession,
        store: AppStore
    ) async throws -> MemoryAuditReport {
        let workspace = session.ensureNarrativeState()
        let projectID = session.project.id
        let fileStore = store.fileStore
        let canReadByPage = session.canReadByPage
        let pageCount = session.bodyPageCount
        let fallbackManuscript: String
        if canReadByPage {
            fallbackManuscript = ""
        } else {
            fallbackManuscript = session.manuscript
        }

        return try await Task.detached(priority: .userInitiated) {
            let pages: [String]
            if canReadByPage {
                pages = (0..<pageCount).compactMap { fileStore.loadBodyPage(projectID, index: $0) }
            } else {
                pages = fallbackManuscript
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty ? [] : [fallbackManuscript]
            }
            return try MemoryAuditor.audit(
                workspace: workspace,
                manuscriptPages: pages
            )
        }.value
    }

    @discardableResult
    static func applyMemoryCleanup(
        findings: [MemoryFinding],
        session: ProjectSession
    ) throws -> Int {
        var workspace = session.ensureNarrativeState()
        let cleaned = try MemoryAuditor.applyCleanup(
            findings: findings,
            workspace: &workspace
        )
        if cleaned > 0 {
            session.noteNarrativeStateUpdated(workspace)
        }
        return cleaned
    }
}
