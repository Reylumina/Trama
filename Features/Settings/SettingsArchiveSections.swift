import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 书项目存档

/// 单本书的导出 / 导入。
///
/// 本块负责项目选择、导出打包及导入 / 导出按钮；导航和系统文件面板由 `SettingsArchivePage` 持有。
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

            Button {
                prepareExport()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    if isPreparingExport {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.footnote.weight(.semibold))
                    }
                    Text(isPreparingExport ? "正在打包…" : "导出书项目")
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Theme.Layout.controlHeight)
            }
            .disabled(store.activeProjects.isEmpty || isPreparingExport)

            Button {
                onPickFile()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.footnote.weight(.semibold))
                    Text("导入书项目存档")
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Theme.Layout.controlHeight)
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
        // 先将挂起的编辑变更同步落盘，再从磁盘读取全文，避免阻塞主线程并确保获取最新改动。
        let session = store.cachedSession(for: project.id)
        let files = store.fileStore
        let universeEntries = store.settings.universeEntries
        Task { @MainActor in
            do {
                await session?.saveNowAndWait()
                let data = try await Task.detached(priority: .userInitiated) {
                    let narrative: NarrativeState?
                    switch files.narrative.loadWorkspaceState(projectID: project.id) {
                    case .loaded(let ws):
                        narrative = ws
                    case .missing:
                        narrative = nil
                    case .corrupted:
                        throw ArchiveError.corruptedDetail(isFull: false, detail: "《\(project.title)》的叙事账本已损坏，已中止导出以防静默丢数据。")
                    case .keyUnavailable:
                        throw ArchiveError.corruptedDetail(isFull: false, detail: "设备密钥暂不可用，无法读取《\(project.title)》的叙事账本。")
                    }
                    let backup = Archive.ProjectBackup(
                        project: project,
                        payload: try files.loadVerifiedFullPayload(project.id),
                        universeEntries: universeEntries,
                        narrative: narrative
                    )
                    return try Archive.makeProjectArchive([backup])
                }.value
                onExportReady(data, Archive.filename(kind: .project))
            } catch {
                store.errorMessage = error.localizedDescription
            }
            isPreparingExport = false
        }
    }

}

// MARK: - 全量存档

/// 全量存档（JSON）：全部项目与设置（API Key 存 Keychain，不随存档导出）。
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

            Button {
                prepareExport()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    if isPreparingExport {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "archivebox")
                            .font(.footnote.weight(.semibold))
                    }
                    Text(isPreparingExport ? "正在打包…" : "导出全部书项目")
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Theme.Layout.controlHeight)
            }
            .disabled(store.projects.isEmpty || isPreparingExport)

            Button {
                onPickFile()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.footnote.weight(.semibold))
                    Text("导入全量存档")
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Theme.Layout.controlHeight)
            }
        } header: {
            AppSectionHeader(title: "全部项目")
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
        let universeEntries = store.settings.universeEntries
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
                        universeEntries: universeEntries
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
        universeEntries: [UniverseEntry]
    ) throws -> Data {
        let backups = try projects.map { project -> Archive.ProjectBackup in
            let narrative: NarrativeState?
            switch files.narrative.loadWorkspaceState(projectID: project.id) {
            case .loaded(let ws):
                narrative = ws
            case .missing:
                narrative = nil
            case .corrupted:
                throw ArchiveError.corruptedDetail(isFull: true, detail: "《\(project.title)》的叙事账本已损坏，已中止导出以防静默丢数据。")
            case .keyUnavailable:
                throw ArchiveError.corruptedDetail(isFull: true, detail: "设备密钥暂不可用，无法读取《\(project.title)》的叙事账本。")
            }
            return Archive.ProjectBackup(
                project: project,
                payload: try files.loadVerifiedFullPayload(project.id),
                universeEntries: universeEntries,
                narrative: narrative
            )
        }
        return try Archive.makeFullArchive(settings: settings, projects: backups)
    }

}
