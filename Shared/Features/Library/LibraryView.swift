// 书架根页面：继续写作、全部书稿与回收站/设置入口。
//
// 提供快捷回到当前项目、切换书稿及进入回收站等核心入口；右上角提供新建入口。
// 列表以书脊、书名和最近编辑时间作为索引。
//
// 宽屏（iPad、可调整大小的窗口）下列表按 `Theme.Layout.formMaxWidth` 居中，
// 页面底色铺满，内容不随窗口拉伸。

import CoreModelKit
import SwiftUI

struct LibraryView: View {
    let store: AppStore
    /// 当前活跃书稿项目；由 `RootView` 传入，用于标明当前写作项。
    var activeProjectID: String? = nil
    let onOpen: (Project) -> Void
    /// 跳转设置回调：由 `RootView` 负责关闭书架并切换至设置选项卡。
    var onOpenSettings: (() -> Void)? = nil
    /// 可选的项目重置回调；为空时列表行不提供重置操作。
    var onResetProject: ((Project) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var editTarget: LibraryEditTarget?
    @State private var branchTarget: Project?
    @State private var pendingReset: Project?
    @State private var showTrashOnLaunch = false
    @State private var didApplyLaunch = false

    init(
        store: AppStore,
        activeProjectID: String? = nil,
        onOpen: @escaping (Project) -> Void,
        onOpenSettings: (() -> Void)? = nil,
        onResetProject: ((Project) -> Void)? = nil
    ) {
        self.store = store
        self.activeProjectID = activeProjectID
        self.onOpen = onOpen
        self.onOpenSettings = onOpenSettings
        self.onResetProject = onResetProject
    }

    var body: some View {
        libraryList
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: Theme.Layout.formMaxWidth)
            .frame(maxWidth: .infinity)
            .softScrollEdge()
            // 移入回收站、新建、恢复都会增删行；列表增删使用 motionLayout。
            .themeAnimation(Theme.motionLayout, value: store.activeProjects.count)
            .groupedPageBackground()
            .navigationTitle("书架")
            .navigationBarTitleDisplayMode(.large)
            .presentationDragIndicator(.visible)
            .toolbar { toolbarContent }
            .sheet(item: $editTarget) { editorSheet(for: $0) }
            .sheet(item: $branchTarget) { project in
                LibraryBranchesSheet(store: store, project: project, onOpen: onOpen)
            }
            .alert(resetAlertTitle, isPresented: isResetAlertPresented) {
                resetAlertButtons
            } message: {
                Text("保留正文与章节，清空档案、剧情、规则与对话。")
            }
            .sensoryFeedback(.warning, trigger: pendingReset != nil)
            .navigationDestination(isPresented: $showTrashOnLaunch) {
                LibraryTrashView(store: store)
            }
            .task { await applyLaunchTrashIfNeeded() }
    }

    private var libraryList: some View {
        List {
            continueSection
            booksSection
            placesSection
        }
    }

    @ViewBuilder
    private var continueSection: some View {
        if let project = continueProject {
            Section {
                continueRow(for: project)
            } header: {
                AppSectionHeader(title: "继续写作")
            }
        }
    }

    private func continueRow(for project: Project) -> some View {
        LibraryContinueRow(project: project) {
            onOpen(project)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("完成") { dismiss() }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                editTarget = .newProject
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("新建书项目")
        }
    }

    private var resetAlertTitle: String {
        pendingReset.map { "重置「\($0.shelfTitle)」？" } ?? "重置本书？"
    }

    private var isResetAlertPresented: Binding<Bool> {
        Binding(
            get: { pendingReset != nil },
            set: { if !$0 { pendingReset = nil } }
        )
    }

    @ViewBuilder
    private var resetAlertButtons: some View {
        Button("重置", role: .destructive, action: confirmReset)
        Button("取消", role: .cancel) { pendingReset = nil }
    }

    private func confirmReset() {
        if let project = pendingReset {
            onResetProject?(project)
        }
        pendingReset = nil
    }

    // MARK: - 全部书稿

    private var booksSection: some View {
        Section {
            booksSectionContent
        } header: {
            AppSectionHeader(title: "全部书稿")
        }
    }

    @ViewBuilder
    private var booksSectionContent: some View {
        let projects = sortedActiveProjects
        let counts = branchCounts
        if projects.isEmpty {
            emptyBooksRow
        } else {
            ForEach(projects) { project in
                projectRow(project, branchCount: counts[project.branchRootId] ?? 1)
            }
        }
    }

    private func projectRow(_ project: Project, branchCount: Int) -> some View {
        LibraryProjectRow(
            project: project,
            branchCount: branchCount,
            isCurrent: project.id == activeProjectID,
            onOpen: { onOpen(project) },
            onRename: { editTarget = .rename(project) },
            onSynopsis: { editTarget = .synopsis(project) },
            onBranches: { branchTarget = project },
            onReset: onResetProject.map { _ in { pendingReset = project } },
            onTrash: { trash(project) }
        )
    }

    private var emptyBooksRow: some View {
        EmptyStateView(
            symbol: "books.vertical",
            title: "还没有书项目",
            actionTitle: "新建书项目",
            isPrimaryAction: true,
            action: { editTarget = .newProject }
        )
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - 回收站 / 设置

    private var placesSection: some View {
        Section {
            trashLink
            settingsButton
        }
    }

    private var trashLink: some View {
        NavigationLink {
            LibraryTrashView(store: store)
        } label: {
            AppSettingsRow(
                title: "回收站",
                symbol: "trash",
                detail: store.trashedProjects.isEmpty
                    ? nil
                    : store.trashedProjects.count.formatted()
            )
        }
    }

    @ViewBuilder
    private var settingsButton: some View {
        if let onOpenSettings {
            Button(action: onOpenSettings) {
                settingsButtonLabel
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
        }
    }

    private var settingsButtonLabel: some View {
        HStack(spacing: Theme.Spacing.s) {
            AppSettingsRow(title: "设置", symbol: "gearshape")
            Image(systemName: "chevron.right")
                .font(Font.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    // MARK: - 数据

    /// 仅展示当前活跃书稿；无活跃项目时隐藏顶部区域。
    private var continueProject: Project? {
        guard let activeProjectID else { return nil }
        return store.activeProjects.first { $0.id == activeProjectID }
    }

    /// 进行中的书项目按最近修改时间倒序排列。
    private var sortedActiveProjects: [Project] {
        store.activeProjects.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 分支根节点至分支数量的映射（排除回收站）；批量计算以避免列表行重复遍历。
    private var branchCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for project in store.activeProjects {
            counts[project.branchRootId, default: 0] += 1
        }
        return counts
    }

    // MARK: - 弹窗

    @ViewBuilder
    private func editorSheet(for target: LibraryEditTarget) -> some View {
        switch target {
        case .newProject:
            LibraryInputSheet(
                navTitle: "新建书项目",
                fieldPlaceholder: "书名",
                confirmLabel: "创建",
                multiline: false,
                allowsEmpty: true,
                initialText: ""
            ) { text in
                createProject(titled: text)
            }

        case .rename(let project):
            LibraryInputSheet(
                navTitle: "重命名",
                fieldPlaceholder: "书名",
                confirmLabel: "保存",
                multiline: false,
                allowsEmpty: false,
                initialText: project.title
            ) { text in
                store.rename(project, to: text)
                store.feedback.toast = "已重命名"
            }

        case .synopsis(let project):
            LibraryInputSheet(
                navTitle: "书项目简介",
                fieldPlaceholder: "简介",
                confirmLabel: "保存",
                multiline: true,
                allowsEmpty: true,
                initialText: project.synopsis
            ) { text in
                store.setSynopsis(project, to: text)
                store.feedback.toast = "已更新简介"
            }
        }
    }

    // MARK: - 动作

    private func applyLaunchTrashIfNeeded() async {
        #if DEBUG
        // 截图流水线：`-openTrash` 在书架出现后推进回收站。
        guard !didApplyLaunch, LaunchArguments.opensTrash else { return }
        didApplyLaunch = true
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        showTrashOnLaunch = true
        #endif
    }

    /// 新建成功后直接进入工作区；创建失败时由 `createProject` 设置错误信息，此处不执行跳转。
    private func createProject(titled title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // 未命名项目规范写入默认标题，确保列表展示与重命名弹窗保持一致。
        let finalTitle = trimmed.isEmpty ? Project.untitledTitle : trimmed
        guard let project = store.createProject(title: finalTitle) else { return }
        guard store.activeProjects.contains(where: { $0.id == project.id }) else { return }
        store.feedback.toast = "已新建「\(project.shelfTitle)」"
        onOpen(project)
    }

    @MainActor
    private func trash(_ project: Project) {
        store.trash(project)
        store.feedback.showToast("已移入回收站", actionTitle: "撤销") {
            store.restore(project)
        }
    }
}
