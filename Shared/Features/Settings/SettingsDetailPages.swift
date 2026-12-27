// 设置二级页：存档与备份、存储与用量、外观及关于。

import SwiftUI
import UniformTypeIdentifiers

/// 存档与备份页：单书与全量存档的导入导出。
///
/// 导入与导出面板挂载在当前页面，避免因文件选择器收起转场冲突导致后续弹窗被系统丢弃。
struct SettingsArchivePage: View {
    let store: AppStore

    @State private var pendingImport: ArchiveImportRequest?
    @State private var exportDocument: ArchiveFileDocument?
    @State private var exportFilename = "project.json"
    @State private var exportToast = ""
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var isPreparingAnyExport = false

    var body: some View {
        Form {
            ProjectArchiveSection(
                store: store,
                isPreparingAnyExport: $isPreparingAnyExport,
                onPickFile: { pickArchive(.project) },
                onExportReady: { data, filename in
                    presentExport(data: data, filename: filename, toast: "书项目存档已导出")
                }
            )
            FullArchiveSection(
                store: store,
                isPreparingAnyExport: $isPreparingAnyExport,
                onPickFile: { pickArchive(.full) },
                onExportReady: { data, filename in
                    presentExport(data: data, filename: filename, toast: "全量存档已导出")
                }
            )
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.item]
        ) { result in
            handleImportResult(result)
        }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: .json,
            defaultFilename: exportFilename
        ) { result in
            handleExportResult(result)
        }
        .navigationTitle("存档与备份")
        .navigationBarTitleDisplayMode(.inline)
        .settingsFormColumn()
        .navigationDestination(item: $pendingImport) { request in
            ArchiveImportFlowView(store: store, request: request)
        }
    }

    @State private var pendingImportKind: ArchiveImportKind = .project

    @MainActor
    private func pickArchive(_ kind: ArchiveImportKind) {
        pendingImportKind = kind
        isImporting = true
    }

    @MainActor
    private func handleImportResult(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            guard !settingsIsUserCancelled(error) else { return }
            store.feedback.errorMessage = "读取存档失败：\(error.localizedDescription)"
        case .success(let url):
            pendingImport = ArchiveImportRequest(kind: pendingImportKind, url: url)
        }
    }

    @MainActor
    private func presentExport(data: Data, filename: String, toast: String) {
        exportDocument = ArchiveFileDocument(data: data)
        exportFilename = filename
        exportToast = toast
        isExporting = true
    }

    @MainActor
    private func handleExportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            store.feedback.showToast(exportToast)
        case .failure(let error):
            guard !settingsIsUserCancelled(error) else { return }
            store.feedback.errorMessage = "导出失败：\(error.localizedDescription)"
        }
    }
}

/// 存储与用量页：本地占用、Token 消耗与清零入口。
struct SettingsStoragePage: View {
    let store: AppStore

    var body: some View {
        Form {
            SettingsStorageSection(store: store)
            TokenUsageSection(store: store)
            TokenResetSection(store: store)
        }
        .navigationTitle("存储与用量")
        .navigationBarTitleDisplayMode(.inline)
        .settingsFormColumn()
    }
}

/// 外观与交互 → 外观。
struct SettingsAppearancePage: View {
    let store: AppStore

    var body: some View {
        Form {
            AppearanceSection(store: store)
            SettingsAnimationSection(store: store)
            SettingsHapticsSection(store: store)
        }
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
        .settingsFormColumn()
    }
}

/// 关于页：版本信息、规格、致谢与调试自检。
struct SettingsAboutPage: View {
    let store: AppStore

    @State private var selfTestReport: String?

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                    Text(Attribution.versionLine)
                        .font(Theme.heading)
                        .foregroundStyle(.primary)
                    Text(Attribution.productSummary)
                        .font(Theme.labelSmall)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Spacing.s)
            } header: {
                AppSectionHeader(title: "应用")
            }

            Section {
                AppValueRow(title: "当前版本", value: "v\(Attribution.shortVersion) (\(Attribution.buildNumber))")
                AppValueRow(title: "存档格式", value: "JSON")
                AppValueRow(title: "本地存储", value: "AES-256-GCM 加密")
            } header: {
                AppSectionHeader(title: "规格")
            }

            Section {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(Attribution.creditLine)
                        .font(Theme.labelSmall)
                        .foregroundStyle(.primary)
                    Text(Attribution.portNotice)
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, Theme.Spacing.xs)
            } header: {
                AppSectionHeader(title: "致谢与声明")
            }

            #if DEBUG
            Section {
                DisclosureGroup("开发者自检") {
                    Text(selfTestReport ?? "尚未运行")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, Theme.Spacing.xs)
                }
            }
            #endif
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .settingsFormColumn()
        .task {
            #if DEBUG
            selfTestReport = ArchiveSelfTest.run()
            #endif
        }
    }
}
