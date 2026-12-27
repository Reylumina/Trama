import CoreModelKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import CoreNarrativeKit

// MARK: - 共用行与账本读取

private struct ArchiveActionRow: View {
    let title: String
    let symbol: String
    let isLoading: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: symbol)
                    .font(.footnote.weight(.semibold))
            }
            Text(title)
            Spacer(minLength: 0)
        }
        .frame(minHeight: Theme.Layout.controlHeight)
    }
}

private nonisolated func loadArchiveNarrative(
    files: FileStore,
    project: Project,
    isFull: Bool
) throws -> NarrativeState? {
    switch files.narrative.loadWorkspaceState(projectID: project.id) {
    case .loaded(let workspace):
        workspace
    case .missing:
        nil
    case .corrupted:
        throw ArchiveError.corruptedDetail(
            isFull: isFull,
            detail: "《\(project.title)》的叙事账本已损坏，已中止导出以防静默丢数据。"
        )
    case .keyUnavailable:
        throw ArchiveError.corruptedDetail(
            isFull: isFull,
            detail: "设备密钥暂不可用，无法读取《\(project.title)》的叙事账本。"
        )
    }
}

// MARK: - 书项目存档

/// 单本书的导出 / 导入。
///
/// 本块负责项目选择、导出打包及导入 / 导出按钮；导航和系统文件面板由 `SettingsArchivePage` 持有。
struct ProjectArchiveSection: View {
    let store: AppStore
    @Binding var isPreparingAnyExport: Bool
    let onPickFile: () -> Void
    let onExportReady: (Data, String) -> Void

    @State private var selectedProjectID: String?
    @State private var isPreparingExport = false
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        Section {
            Picker("书项目", selection: $selectedProjectID) {
                ForEach(store.activeProjects) { project in
                    Text(project.title.isEmpty ? Project.untitledTitle : project.title)
                        .tag(Optional(project.id))
                }
            }
            .pickerStyle(.menu)

            Button(action: prepareExport) {
                ArchiveActionRow(
                    title: isPreparingExport ? "正在打包…" : "导出书项目",
                    symbol: "square.and.arrow.up",
                    isLoading: isPreparingExport
                )
            }
            .disabled(store.activeProjects.isEmpty || isPreparingAnyExport)

            Button(action: onPickFile) {
                ArchiveActionRow(
                    title: "导入书项目存档",
                    symbol: "square.and.arrow.down",
                    isLoading: false
                )
            }
            .disabled(isPreparingAnyExport)
        } header: {
            AppSectionHeader(title: "书项目存档")
        }
        .task(id: store.activeProjects.count) {
            if selectedProjectID == nil {
                selectedProjectID = store.activeProjects.first?.id
            }
        }
        .onDisappear {
            exportTask?.cancel()
            exportTask = nil
        }
    }

    private var selectedProject: Project? {
        store.activeProjects.first { $0.id == selectedProjectID }
            ?? store.activeProjects.first
    }

    @MainActor
    private func prepareExport() {
        guard !isPreparingAnyExport else { return }
        guard let project = selectedProject else {
            store.feedback.errorMessage = "书架里还没有书项目"
            return
        }
        isPreparingExport = true
        isPreparingAnyExport = true
        // 先将挂起的编辑变更同步落盘，再从磁盘读取全文，避免阻塞主线程并确保获取最新改动。
        let session = store.sessionRegistry.session(for: project.id)
        let files = store.fileStore
        let universeEntries = store.settings.universeEntries
        exportTask?.cancel()
        exportTask = Task { @MainActor in
            defer {
                isPreparingExport = false
                isPreparingAnyExport = false
                exportTask = nil
            }
            do {
                await session?.saveNowAndWait()
                let data = try await Self.buildProjectArchiveData(
                    project: project,
                    files: files,
                    universeEntries: universeEntries
                )
                guard !Task.isCancelled else { return }
                onExportReady(data, Archive.filename(kind: .project))
            } catch {
                guard !Task.isCancelled else { return }
                store.feedback.errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func buildProjectArchiveData(
        project: Project,
        files: FileStore,
        universeEntries: [UniverseEntry]
    ) async throws -> Data {
        let narrative = try loadArchiveNarrative(files: files, project: project, isFull: false)
        let backup = Archive.ProjectBackup(
            project: project,
            payload: try files.loadVerifiedFullPayload(project.id),
            universeEntries: universeEntries,
            narrative: narrative
        )
        return try Archive.makeProjectArchive([backup])
    }
}

// MARK: - 全量存档

/// 全量存档（JSON）：全部项目与设置（API Key 存 Keychain，不随存档导出）。
struct FullArchiveSection: View {
    let store: AppStore
    @Binding var isPreparingAnyExport: Bool
    let onPickFile: () -> Void
    let onExportReady: (Data, String) -> Void

    @State private var isPreparingExport = false
    @State private var exportTask: Task<Void, Never>?

    var body: some View {
        Section {
            AppValueRow(
                title: "项目",
                value: "\(store.projects.count) 个（回收站 \(store.trashedProjects.count)）"
            )

            Button(action: prepareExport) {
                ArchiveActionRow(
                    title: isPreparingExport ? "正在打包…" : "导出全部书项目",
                    symbol: "archivebox",
                    isLoading: isPreparingExport
                )
            }
            .disabled(store.projects.isEmpty || isPreparingAnyExport)

            Button(action: onPickFile) {
                ArchiveActionRow(
                    title: "导入全量存档",
                    symbol: "square.and.arrow.down.on.square",
                    isLoading: false
                )
            }
            .disabled(isPreparingAnyExport)
        } header: {
            AppSectionHeader(title: "全部项目")
        }
        .onDisappear {
            exportTask?.cancel()
            exportTask = nil
        }
    }

    @MainActor
    private func prepareExport() {
        guard !isPreparingAnyExport else { return }
        guard !store.projects.isEmpty else {
            store.feedback.errorMessage = "书架里还没有书项目"
            return
        }
        isPreparingExport = true
        isPreparingAnyExport = true
        let projects = store.projects
        let sessions = projects.compactMap { store.sessionRegistry.session(for: $0.id) }
        let files = store.fileStore
        let settings = store.settings
        let activeProjectID = store.sessionRegistry.activeProjectID ?? ""
        exportTask?.cancel()
        exportTask = Task { @MainActor in
            defer {
                isPreparingExport = false
                isPreparingAnyExport = false
                exportTask = nil
            }
            do {
                for session in sessions {
                    await session.saveNowAndWait()
                }
                let data = try await Self.buildFullArchiveData(
                    projects: projects,
                    files: files,
                    settings: settings,
                    activeProjectID: activeProjectID
                )
                guard !Task.isCancelled else { return }
                onExportReady(data, Archive.filename(kind: .full))
            } catch {
                guard !Task.isCancelled else { return }
                store.feedback.errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func buildFullArchiveData(
        projects: [Project],
        files: FileStore,
        settings: AppSettings,
        activeProjectID: String
    ) async throws -> Data {
        // 宇宙条目随 settings.universeEntries 统一保存一次，不在每本书内重复写入。
        let backups = try projects.map { project -> Archive.ProjectBackup in
            let narrative = try loadArchiveNarrative(files: files, project: project, isFull: true)
            return Archive.ProjectBackup(
                project: project,
                payload: try files.loadVerifiedFullPayload(project.id),
                universeEntries: [],
                narrative: narrative
            )
        }
        return try Archive.makeFullArchive(
            settings: settings,
            projects: backups,
            activeProjectID: activeProjectID
        )
    }
}
