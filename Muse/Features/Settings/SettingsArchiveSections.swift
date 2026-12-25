import CoreModelKit
import Foundation
import SwiftUI

// MARK: - 共用按钮行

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

// MARK: - 书项目存档

/// 单本书的导出 / 导入；仅写 Muse 自身格式。
struct ProjectArchiveSection: View {
    let store: AppStore
    let onPickFile: () -> Void
    let onExportReady: (Data, String) -> Void

    @State private var selectedProjectID: String?
    @State private var isPreparingExport = false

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
            .disabled(store.activeProjects.isEmpty || isPreparingExport)

            Button(action: onPickFile) {
                ArchiveActionRow(
                    title: "导入书项目存档",
                    symbol: "square.and.arrow.down",
                    isLoading: false
                )
            }
        } header: {
            AppSectionHeader(title: "书项目存档")
        }
        .task(id: store.activeProjects.count) {
            if selectedProjectID == nil {
                selectedProjectID = store.activeProjects.first?.id
            }
        }
    }

    private var selectedProject: Project? {
        store.activeProjects.first { $0.id == selectedProjectID }
            ?? store.activeProjects.first
    }

    @MainActor
    private func prepareExport() {
        guard let project = selectedProject else {
            store.errorMessage = "书架里还没有书项目"
            return
        }
        isPreparingExport = true
        let session = store.cachedSession(for: project.id)
        let files = store.fileStore
        Task { @MainActor in
            defer { isPreparingExport = false }
            do {
                await session?.saveNowAndWait()
                let data = try await Task.detached(priority: .userInitiated) {
                    try Self.buildProjectArchiveData(project: project, files: files)
                }.value
                onExportReady(data, Archive.filename(kind: .project))
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func buildProjectArchiveData(
        project: Project,
        files: FileStore
    ) throws -> Data {
        let payload = try files.loadVerifiedFullPayload(project.id)
        let backup = Archive.ProjectBackup(project: project, payload: payload)
        return try Archive.makeProjectArchive([backup])
    }
}

// MARK: - 全量存档

/// 全量 Muse 存档：全部项目与设置（不含 API Key）。
struct FullArchiveSection: View {
    let store: AppStore
    let onPickFile: () -> Void
    let onExportReady: (Data, String) -> Void

    @State private var isPreparingExport = false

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
            .disabled(store.projects.isEmpty || isPreparingExport)

            Button(action: onPickFile) {
                ArchiveActionRow(
                    title: "导入全量存档",
                    symbol: "square.and.arrow.down.on.square",
                    isLoading: false
                )
            }
        } header: {
            AppSectionHeader(title: "全部项目")
        } footer: {
            Text("API Key 不写入备份；Muse 仅导入自身格式的备份文件。")
                .font(Theme.metadata)
        }
    }

    @MainActor
    private func prepareExport() {
        guard !store.projects.isEmpty else {
            store.errorMessage = "书架里还没有书项目"
            return
        }
        isPreparingExport = true
        let projects = store.projects
        let sessions = projects.compactMap { store.cachedSession(for: $0.id) }
        let files = store.fileStore
        let settings = store.settings
        let activeProjectID = store.activeProjectID ?? ""
        Task { @MainActor in
            defer { isPreparingExport = false }
            do {
                for session in sessions {
                    await session.saveNowAndWait()
                }
                let data = try await Task.detached(priority: .userInitiated) {
                    try Self.buildFullArchiveData(
                        projects: projects,
                        files: files,
                        settings: settings,
                        activeProjectID: activeProjectID
                    )
                }.value
                onExportReady(data, Archive.filename(kind: .full))
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func buildFullArchiveData(
        projects: [Project],
        files: FileStore,
        settings: AppSettings,
        activeProjectID: String
    ) throws -> Data {
        let backups = try projects.map { project -> Archive.ProjectBackup in
            Archive.ProjectBackup(
                project: project,
                payload: try files.loadVerifiedFullPayload(project.id)
            )
        }
        return try Archive.makeFullArchive(
            settings: settings,
            projects: backups,
            activeProjectID: activeProjectID
        )
    }
}
