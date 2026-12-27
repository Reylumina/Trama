import Foundation
import CoreNarrativeKit

extension NarrativeStore {

    /// 按先写子文件、最后写 `manifest.json` 作为提交点的顺序落盘，确保并发或中断下状态一致。
    func saveWorkspace(_ workspace: NarrativeState, projectID: String) throws {
        try saveWorkspace(workspace, previous: nil, projectID: projectID)
    }

    private struct SaveContext {
        let projectID: String
        let narrativeDir: URL
        let entitiesDir: URL
        let encoder: JSONEncoder
        let fileManager: FileManager
        let canDiff: Bool
    }

    /// 通过同目录暂存区原子提交叙事状态，避免中途崩溃或写失败导致 `narrative/*` 半写入。
    func saveWorkspace(
        _ workspace: NarrativeState,
        previous: NarrativeState?,
        projectID: String,
        expectedWriteToken: UInt64? = nil
    ) throws {
        do {
            if let expectedWriteToken {
                let currentToken = Self.currentWriteToken(for: projectID)
                guard currentToken == expectedWriteToken else {
                    Self.logger.debug(
                        "跳过过期叙事写入 projectID=\(projectID, privacy: .private) expected=\(expectedWriteToken) current=\(currentToken)"
                    )
                    return
                }
            }
            if let previous, workspace.hasSameRevision(as: previous), hasWorkspace(projectID: projectID) {
                return
            }

            let fm = FileManager.default
            let targetDir = narrativeDirectory(projectID)
            let parentDir = targetDir.deletingLastPathComponent()
            let stagingDir = parentDir.appendingPathComponent(".narrative-staging-\(UUID().uuidString)", isDirectory: true)
            let stagingEntitiesDir = stagingDir.appendingPathComponent("entities", isDirectory: true)
            defer {
                if fm.fileExists(atPath: stagingDir.path) {
                    try? fm.removeItem(at: stagingDir)
                }
            }

            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: targetDir.path) {
                try fm.copyItem(at: targetDir, to: stagingDir)
                try fm.createDirectory(at: stagingEntitiesDir, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: stagingEntitiesDir, withIntermediateDirectories: true)
            }

            let canDiff = previous != nil
                && fm.fileExists(atPath: stagingDir.appendingPathComponent("manifest.json").path)
                && fm.fileExists(atPath: stagingDir.appendingPathComponent("story_graph.json").path)
                && fm.fileExists(atPath: stagingDir.appendingPathComponent("pyramid.json").path)
            let ctx = SaveContext(
                projectID: projectID,
                narrativeDir: stagingDir,
                entitiesDir: stagingEntitiesDir,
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
            pruneOrphanEntityFiles(expectedEntityFiles, in: stagingEntitiesDir, fileManager: fm)

            if let expectedWriteToken {
                let currentToken = Self.currentWriteToken(for: projectID)
                guard currentToken == expectedWriteToken else {
                    Self.logger.debug(
                        "跳过过期叙事写入（提交前） projectID=\(projectID, privacy: .private) expected=\(expectedWriteToken) current=\(currentToken)"
                    )
                    return
                }
            }

            // 原子切换暂存目录至正式 `narrative/` 目录。
            if fm.fileExists(atPath: targetDir.path) {
                _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
            } else {
                try fm.moveItem(at: stagingDir, to: targetDir)
            }
        } catch {
            Self.logger.error(
                "保存叙事工作区失败 projectID=\(projectID, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            throw error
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
                to: ctx.narrativeDir.appendingPathComponent("story_graph.json")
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
        let targetURL = ctx.narrativeDir.appendingPathComponent("ledgers.json")
        let ledgersPathExists = ctx.fileManager.fileExists(atPath: targetURL.path)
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
            to: targetURL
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
            to: ctx.narrativeDir.appendingPathComponent("pyramid.json")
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
            entityIDs: sortedEntityIDs,
            pendingSyncNodeIDs: workspace.pendingSyncNodeIDs,
            syncedManuscriptUTF16Offset: workspace.syncedManuscriptUTF16Offset,
            activePOVCharacterID: workspace.activePOVCharacterID,
            revision: workspace.revision
        )
        try fileStore.writeEncrypted(
            try ctx.encoder.encode(manifest),
            to: ctx.narrativeDir.appendingPathComponent("manifest.json")
        )
    }

    private func pruneOrphanEntityFiles(
        _ expectedEntityFiles: Set<String>?,
        in entitiesDir: URL,
        fileManager: FileManager
    ) {
        guard let expectedEntityFiles else { return }
        let existing: [String]
        do {
            existing = try fileManager.contentsOfDirectory(atPath: entitiesDir.path)
        } catch {
            Self.logger.error(
                "枚举实体目录失败 path=\(entitiesDir.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        for name in existing where name.hasSuffix(".json") && !expectedEntityFiles.contains(name) {
            do {
                try fileManager.removeItem(at: entitiesDir.appendingPathComponent(name))
            } catch {
                Self.logger.error(
                    "清理孤立实体文件失败 name=\(name, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    /// 孤立持久化单个实体页，不触碰兄弟实体或其他状态文件。
    func saveEntityPage(_ page: EntityPage, projectID: String) throws {
        do {
            let entDir = entitiesDirectory(projectID)
            try FileManager.default.createDirectory(at: entDir, withIntermediateDirectories: true)
            let encoder = Self.makeEncoder()
            let decoder = Self.makeDecoder()
            try fileStore.writeEncrypted(
                try encoder.encode(page),
                to: entityFileURL(entityID: page.id, projectID: projectID)
            )

            let manifestFileURL = manifestURL(projectID)
            switch fileStore.readEncryptedResult(manifestFileURL) {
            case .loaded(let data):
                let decoded: Manifest?
                do {
                    decoded = try decoder.decode(Manifest.self, from: data)
                } catch {
                    Self.logger.error(
                        "保存实体时解码 manifest 失败 projectID=\(projectID, privacy: .private): \(error.localizedDescription, privacy: .private)"
                    )
                    decoded = nil
                }
                if var manifest = decoded, !manifest.entityIDs.contains(page.id) {
                    manifest.entityIDs = (manifest.entityIDs + [page.id]).sorted()
                    try fileStore.writeEncrypted(
                        try encoder.encode(manifest),
                        to: manifestFileURL
                    )
                }
            case .keyUnavailable:
                Self.logger.error(
                    "保存实体时读取 manifest 失败：密钥不可用 projectID=\(projectID, privacy: .private)"
                )
            case .unreadable:
                Self.logger.error(
                    "保存实体时读取 manifest 失败：密文损坏或不可读 projectID=\(projectID, privacy: .private)"
                )
            case .missing:
                break
            }
        } catch {
            Self.logger.error(
                "保存实体页失败 projectID=\(projectID, privacy: .private) entityID=\(page.id, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            throw error
        }
    }
}
