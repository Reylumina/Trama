import Foundation
import CoreNarrativeKit

extension NarrativeStore {

    /// 按先写子文件、最后写 `manifest.json` 作为提交点的顺序落盘，确保并发或中断下状态一致。
    func saveWorkspace(_ workspace: NarrativeState, projectID: String) throws {
        try saveWorkspace(workspace, previous: nil, projectID: projectID)
    }

    private struct SaveContext {
        let projectID: String
        let entitiesDir: URL
        let encoder: JSONEncoder
        let fileManager: FileManager
        let canDiff: Bool
    }

    /// 增量落盘叙事状态：按内容快照判脏，剧情时间线直接加密原子写入 `story_graph.json`。
    func saveWorkspace(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        projectID: String,
        expectedWriteToken: UInt64? = nil
    ) throws {
        try NarrativeProjectLock.withLock(for: projectID) {
            if let expectedWriteToken, Self.currentWriteToken(for: projectID) != expectedWriteToken {
                return
            }
            if let previous, workspace.hasSameRevision(as: previous), hasWorkspace(projectID: projectID) {
                return
            }

            let fm = FileManager.default
            let dir = narrativeDirectory(projectID)
            let entDir = entitiesDirectory(projectID)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createDirectory(at: entDir, withIntermediateDirectories: true)

            let canDiff = previous != nil
                && fm.fileExists(atPath: manifestURL(projectID).path)
                && fm.fileExists(atPath: storyGraphURL(projectID).path)
                && fm.fileExists(atPath: pyramidURL(projectID).path)
            let ctx = SaveContext(
                projectID: projectID,
                entitiesDir: entDir,
                encoder: Self.makeEncoder(),
                fileManager: fm,
                canDiff: canDiff
            )

            let graphChanged = try writeStoryGraphIfNeeded(workspace, previous: previous, ctx: ctx)
            try writeLedgersIfNeeded(workspace, previous: previous, graphChanged: graphChanged, ctx: ctx)
            try writePyramidIfNeeded(workspace, previous: previous, ctx: ctx)

            let sortedIDs = workspace.entityPages.keys.sorted()
            let (entitiesChanged, expectedEntityFiles) = try writeEntitiesIfNeeded(
                workspace,
                previous: previous,
                sortedEntityIDs: sortedIDs,
                ctx: ctx
            )
            try writeManifestIfNeeded(
                workspace,
                previous: previous,
                sortedEntityIDs: sortedIDs,
                entitiesChanged: entitiesChanged,
                ctx: ctx
            )
            // 仅在 manifest.json 落盘后再清理孤立文件，防止崩溃时 manifest 引用已删文件导致叙事状态损坏。
            pruneOrphanEntityFiles(expectedEntityFiles, in: entDir, fileManager: fm)
        }
    }

    private func writeStoryGraphIfNeeded(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        ctx: SaveContext
    ) throws -> Bool {
        let graphChanged = !ctx.canDiff || previous?.storyGraph != workspace.storyGraph
        if graphChanged {
            try fileStore.writeEncrypted(
                try ctx.encoder.encode(workspace.storyGraph),
                to: storyGraphURL(ctx.projectID)
            )
        }
        return graphChanged
    }

    private func writeLedgersIfNeeded(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        graphChanged: Bool,
        ctx: SaveContext
    ) throws {
        let ledgersPathExists = ctx.fileManager.fileExists(atPath: ledgersURL(ctx.projectID).path)
        let headChanged = previous?.storyGraph.headNodeID != workspace.storyGraph.headNodeID
        let currentLedger = NarrativeLedger(state: workspace)
        let previousLedger = previous.map { NarrativeLedger(state: $0) }
        let bodyChanged = previousLedger.map { $0 != currentLedger } ?? true
        let ledgersChanged = !ctx.canDiff
            || !ledgersPathExists
            || headChanged
            || (!workspace.hasLiveLedgers && graphChanged)
            || bodyChanged
        guard ledgersChanged else { return }

        guard !ctx.canDiff || workspace.hasLiveLedgers || currentLedger.hasAnyContent || ledgersPathExists else {
            return
        }
        try fileStore.writeEncrypted(
            try ctx.encoder.encode(currentLedger),
            to: ledgersURL(ctx.projectID)
        )
    }

    private func writePyramidIfNeeded(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        ctx: SaveContext
    ) throws {
        let bodyChanged = previous?.pyramid != workspace.pyramid
            || previous?.anchorIndex != workspace.anchorIndex
        guard !ctx.canDiff || bodyChanged else { return }
        let bundle = PyramidBundle(pyramid: workspace.pyramid, anchorIndex: workspace.anchorIndex)
        try fileStore.writeEncrypted(
            try ctx.encoder.encode(bundle),
            to: pyramidURL(ctx.projectID)
        )
    }

    private func writeEntitiesIfNeeded(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        sortedEntityIDs: [String],
        ctx: SaveContext
    ) throws -> (changed: Bool, expectedFiles: Set<String>?) {
        let entitiesChanged = !ctx.canDiff || previous?.entityPages != workspace.entityPages
        guard entitiesChanged else { return (false, nil) }

        var expected = Set<String>()
        for entityID in sortedEntityIDs {
            guard let page = workspace.entityPages[entityID] else { continue }
            let fileName = Self.safeEntityFileName(for: entityID)
            expected.insert(fileName)
            let targetURL = ctx.entitiesDir.appendingPathComponent(fileName)
            let entityChanged = !ctx.canDiff
                || previous?.entityPages[entityID] != page
                || !ctx.fileManager.fileExists(atPath: targetURL.path)
            if entityChanged {
                try fileStore.writeEncrypted(
                    try ctx.encoder.encode(page),
                    to: targetURL
                )
            }
        }
        return (true, expected)
    }

    private func writeManifestIfNeeded(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        sortedEntityIDs: [String],
        entitiesChanged: Bool,
        ctx: SaveContext
    ) throws {
        let manifestFieldChanged = !ctx.canDiff
            || previous?.schemaVersion != workspace.schemaVersion
            || previous?.reFoldBoundary != workspace.reFoldBoundary
            || previous?.preservedStyle != workspace.preservedStyle
            || previous?.latestStyleLint != workspace.latestStyleLint
            || previous?.pendingSyncNodeIDs != workspace.pendingSyncNodeIDs
            || previous?.syncedManuscriptUTF16Offset != workspace.syncedManuscriptUTF16Offset
            || previous?.activePOVCharacterID != workspace.activePOVCharacterID
            || previous?.revision != workspace.revision
        let entityIndexChanged = entitiesChanged
            && (previous.map { Set($0.entityPages.keys) != Set(workspace.entityPages.keys) } ?? true)
        guard !ctx.canDiff || manifestFieldChanged || entityIndexChanged else { return }

        let manifest = Manifest(
            schemaVersion: workspace.schemaVersion,
            reFoldBoundary: workspace.reFoldBoundary,
            preservedStyle: workspace.preservedStyle,
            latestStyleLint: workspace.latestStyleLint,
            entityIDs: sortedEntityIDs,
            pendingSyncNodeIDs: workspace.pendingSyncNodeIDs,
            syncedManuscriptUTF16Offset: workspace.syncedManuscriptUTF16Offset,
            activePOVCharacterID: workspace.activePOVCharacterID,
            revision: workspace.revision
        )
        try fileStore.writeEncrypted(
            try ctx.encoder.encode(manifest),
            to: manifestURL(ctx.projectID)
        )
    }

    private func pruneOrphanEntityFiles(
        _ expectedEntityFiles: Set<String>?,
        in entitiesDir: URL,
        fileManager: FileManager
    ) {
        guard let expectedEntityFiles,
              let existing = try? fileManager.contentsOfDirectory(atPath: entitiesDir.path) else {
            return
        }
        for name in existing where name.hasSuffix(".json") && !expectedEntityFiles.contains(name) {
            try? fileManager.removeItem(at: entitiesDir.appendingPathComponent(name))
        }
    }

    /// 孤立持久化单个实体页，不触碰兄弟实体或其他状态文件。
    func saveEntityPage(_ page: EntityPage, projectID: String) throws {
        try NarrativeProjectLock.withLock(for: projectID) {
            let entDir = entitiesDirectory(projectID)
            try FileManager.default.createDirectory(at: entDir, withIntermediateDirectories: true)
            let encoder = Self.makeEncoder()
            let decoder = Self.makeDecoder()
            try fileStore.writeEncrypted(
                try encoder.encode(page),
                to: entityFileURL(entityID: page.id, projectID: projectID)
            )

            if case .loaded(let data) = fileStore.readEncryptedResult(manifestURL(projectID)),
               var manifest = try? decoder.decode(Manifest.self, from: data),
               !manifest.entityIDs.contains(page.id) {
                manifest.entityIDs = (manifest.entityIDs + [page.id]).sorted()
                try fileStore.writeEncrypted(
                    try encoder.encode(manifest),
                    to: manifestURL(projectID)
                )
            }
        }
    }
}
