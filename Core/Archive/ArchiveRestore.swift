import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension Archive {

    // MARK: - 语义校验

    static func validate(_ payload: ProjectArchivePayload) throws(ArchiveError) {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.projectVersionUnsupported
        }
        guard !payload.projects.isEmpty else {
            throw ArchiveError.emptyProjectArchive
        }
        try validateProjects(payload.projects, isFull: false)
    }

    static func validate(_ payload: FullBackupPayload) throws(ArchiveError) {
        guard payload.formatVersion == payloadVersion else {
            throw ArchiveError.payloadVersionUnsupported
        }
        try validateProjects(payload.projects, isFull: true)
    }

    private static func validateProjects(_ projects: [ProjectBackup], isFull: Bool) throws(ArchiveError) {
        try ArchiveCodec.validateProjectIDs(projects.map(\.projectId), isFull: isFull)
    }

    private static func isSafeProjectID(_ id: String) -> Bool {
        ArchiveCodec.isSafeProjectID(id)
    }

    // MARK: - 落盘

    /// 将校验过的书项目原子写入 `FileStore`（同 id 覆盖，其余项目不动）。
    @discardableResult
    static func restore(
        _ backups: [ProjectBackup],
        into files: FileStore
    ) throws(ArchiveError) -> [Project] {
        guard !backups.isEmpty else { throw ArchiveError.emptyProjectArchive }
        let stagingRoot: URL
        do {
            stagingRoot = try files.makeImportStagingRoot()
        } catch {
            throw ArchiveError.writeFailed(error.localizedDescription)
        }
        defer { files.discardImportStagingRoot(stagingRoot) }
        let stagedFiles = FileStore(root: stagingRoot)
        var stagedProjects: [Project] = []
        stagedProjects.reserveCapacity(backups.count)

        // 先将全部项目写入暂存区完成校验，任一项目失败都不会触动现有书架目录。
        for backup in backups {
            guard isSafeProjectID(backup.projectId) else {
                throw ArchiveError.invalidProjectID(backup.projectId)
            }
            var payload = backup.payload
            var project = backup.project
            if project.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                project.title = Project.untitledTitle
            }
            project.updatedAt = Date()
            project.bodyCharacterCount = payload.manuscript.count
            project.bodyUTF16Length = payload.manuscript.utf16.count

            if let anchor = payload.continuationAnchor,
               anchor < 0 || anchor > payload.manuscript.utf16.count {
                payload.continuationAnchor = nil
            }
            if let boundary = payload.sceneBoundaryOffset,
               boundary < 0 || boundary > payload.manuscript.utf16.count {
                payload.sceneBoundaryOffset = nil
            }
            if payload.chapters.isEmpty, !payload.manuscript.isEmpty {
                payload.chapters = ChapterScanner.scan(payload.manuscript)
            }

            do {
                try stagedFiles.saveProject(project)
                var storedPayload = payload
                storedPayload.manuscript = ""
                try stagedFiles.savePayload(storedPayload, projectID: project.id)
                try stagedFiles.saveBody(
                    payload.manuscript,
                    chapters: payload.chapters,
                    projectID: project.id
                )
                if let narrative = backup.narrative {
                    try stagedFiles.narrative.saveWorkspace(
                        narrative,
                        previous: nil,
                        projectID: project.id
                    )
                }
            } catch {
                throw ArchiveError.writeFailed(error.localizedDescription)
            }
            stagedProjects.append(project)
        }

        return try ArchiveCodec.commitStagedProjects(
            stagedProjects,
            stagingRoot: stagingRoot,
            into: files
        )
    }

    // MARK: - 设置合并

    /// 将全量存档中的设置合入本机：保留供应方密钥索引与外观偏好，
    /// 其余字段以存档为准。
    static func mergeSettings(
        _ imported: AppSettings,
        into local: AppSettings
    ) -> AppSettings {
        var result = ArchiveCodec.mergeBaseSettings(
            imported: imported,
            local: local,
            providers: \.providers,
            activeProviderID: \.activeProviderID,
            theme: \.theme,
            lightPaperTheme: \.lightPaperTheme,
            bodyFontSize: \.bodyFontSize,
            limitAnimationFrameRate: \.limitAnimationFrameRate,
            hapticsEnabled: \.hapticsEnabled,
            contextWindowTokens: \.contextWindowTokens
        )
        if !result.narrativeSyncProviderID.isEmpty,
           !result.providers.contains(where: { $0.id == result.narrativeSyncProviderID }) {
            if !local.narrativeSyncProviderID.isEmpty,
               result.providers.contains(where: { $0.id == local.narrativeSyncProviderID }) {
                result.narrativeSyncProviderID = local.narrativeSyncProviderID
            } else {
                result.narrativeSyncProviderID = ""
            }
        }
        result.universeEntries = mergedUniverseEntries(
            imported.universeEntries,
            with: local.universeEntries
        )

        if !imported.corpusLibraries.contains(where: { !$0.entries.isEmpty }) {
            result.corpusLibraries = local.corpusLibraries
            result.corpusEnabled = local.corpusEnabled
        }
        return result
    }

    /// 单书导入时按 ID 将备份中的宇宙条目并入本机设置，返回是否有新增。
    @discardableResult
    static func mergeProjectUniverseEntries(
        _ backups: [ProjectBackup],
        into settings: inout AppSettings
    ) -> Bool {
        let imported = backups.flatMap(\.universeEntries)
        guard !imported.isEmpty else { return false }
        let merged = mergedUniverseEntries(imported, with: settings.universeEntries)
        guard merged.count != settings.universeEntries.count else { return false }
        settings.universeEntries = merged
        return true
    }

    static func mergedUniverseEntries(
        _ imported: [UniverseEntry],
        with existing: [UniverseEntry]
    ) -> [UniverseEntry] {
        var result = existing
        var ids = Set(existing.map(\.id))
        for entry in imported where ids.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }
}
