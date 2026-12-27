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
        let workspace = session.narrative.ensureState()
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

        return try await Self.performOfflineMemoryAudit(
            workspace: workspace,
            fileStore: fileStore,
            projectID: projectID,
            canReadByPage: canReadByPage,
            pageCount: pageCount,
            fallbackManuscript: fallbackManuscript
        )
    }

    private nonisolated static func performOfflineMemoryAudit(
        workspace: NarrativeState,
        fileStore: FileStore,
        projectID: String,
        canReadByPage: Bool,
        pageCount: Int,
        fallbackManuscript: String
    ) async throws -> MemoryAuditReport {
        try Task.checkCancellation()
        let needsManuscriptPages = !workspace.currentState().epistemicBeliefs.isEmpty
        let pages: [String]
        if !needsManuscriptPages {
            pages = []
        } else if canReadByPage {
            var loadedPages: [String] = []
            loadedPages.reserveCapacity(pageCount)
            for index in 0..<pageCount {
                try Task.checkCancellation()
                if let page = fileStore.loadBodyPage(projectID, index: index) {
                    loadedPages.append(page)
                }
            }
            pages = loadedPages
        } else {
            pages = fallbackManuscript
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ? [] : [fallbackManuscript]
        }
        try Task.checkCancellation()
        return try MemoryAuditor.audit(
            workspace: workspace,
            manuscriptPages: pages
        )
    }

    @discardableResult
    static func applyMemoryCleanup(
        findings: [MemoryFinding],
        session: ProjectSession
    ) async throws -> Int {
        try await ProjectPersistenceRuntime.withLock(projectID: session.project.id) {
            var workspace = session.narrative.ensureState()
            let cleaned = try MemoryAuditor.applyCleanup(
                findings: findings,
                workspace: &workspace
            )
            if cleaned > 0 {
                session.narrative.noteUpdated(workspace)
            }
            return cleaned
        }
    }
}
