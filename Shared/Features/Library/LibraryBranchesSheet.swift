// 同一本书的分支（平行稿）列表：可打开现有分支、新建分支、重命名或移入回收站。
//
// 分支也是独立书稿：行内沿用书架的「书脊、书名与一行元数据」语法。

import CoreModelKit
import SwiftUI

struct LibraryBranchesSheet: View {
    let store: AppStore
    /// 当前活跃分支，用于标记当前查看项。
    let project: Project
    let onOpen: (Project) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorialPalette) private var palette
    @State private var showingCreate = false
    @State private var renamingBranch: Project?
    @State private var renameText = ""
    @State private var trashingBranch: Project?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(branches) { branch in
                        row(branch)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: Theme.Layout.formMaxWidth)
            .frame(maxWidth: .infinity)
            .softScrollEdge()
            .themeAnimation(Theme.motionLayout, value: branches.count)
            .groupedPageBackground()
            .alert("重命名分支", isPresented: renameDialogBinding) {
                TextField("分支名称", text: $renameText)
                Button("保存") { commitRename() }
                Button("取消", role: .cancel) { renamingBranch = nil }
            }
            .navigationTitle("分支")
            .navigationBarTitleDisplayMode(.inline)
            // 当前弹窗会写入 `store.feedback.toast`（分支创建结果）；因根视图 Toast 被
            // 模态层覆盖，在此处单独挂载 Toast 提示。
            .sheetToast()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingCreate = true
                    } label: {
                        Text("新建分支")
                    }
                }
            }
            .sheet(isPresented: $showingCreate) {
                BranchCreateSheet(
                    initialTitle: defaultBranchTitle
                ) { title, includeManuscript in
                    createBranch(title: title, includeManuscript: includeManuscript)
                }
            }
        }
        .alert("移入回收站？", isPresented: trashDialogBinding) {
            Button("移入回收站", role: .destructive) {
                if let branch = trashingBranch {
                    store.trash(branch)
                    store.feedback.toast = "已移入回收站「\(branch.shelfTitle)」"
                }
                trashingBranch = nil
            }
            Button("取消", role: .cancel) { trashingBranch = nil }
        } message: {
            Text("「\(trashingBranch?.shelfTitle ?? "")」可在回收站中恢复。")
        }
    }

    private func row(_ branch: Project) -> some View {
        Button {
            onOpen(branch)
            dismiss()
        } label: {
            HStack(spacing: Theme.Spacing.m) {
                LibraryCoverImage(
                    payload: branch.coverImagePayload,
                    title: branch.title,
                    seed: branch.coverSeed
                )

                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(branch.shelfTitle)
                        .font(Theme.label.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(subtitle(for: branch))
                        .font(Theme.metadata.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: Theme.Spacing.s)

                if branch.id == project.id {
                    StatusPill(text: "当前")
                }
            }
            .frame(minHeight: Theme.Layout.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                beginRename(branch)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            if canTrash(branch) {
                Button(role: .destructive) {
                    trashingBranch = branch
                } label: {
                    Label("移入回收站", systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canTrash(branch) {
                Button(role: .destructive) {
                    trashingBranch = branch
                } label: {
                    Label("移入回收站", systemImage: "trash")
                }
            }
            Button {
                beginRename(branch)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(palette.accent)
        }
    }

    private var branches: [Project] {
        store.branches(of: project)
    }

    /// 主稿或分支序号、真实字数与最近编辑时间合并显示，保持与书架格式一致。
    private func subtitle(for branch: Project) -> String {
        let role = branch.branchOrder == 0 ? "主稿" : "分支 \(branch.branchOrder)"
        let count = (branch.bodyCharacterCount ?? 0).formatted()
        return "\(role) · \(count) 字 · \(LibraryFormat.updatedText(branch.updatedAt))"
    }

    private var defaultBranchTitle: String {
        let maxOrder = store.projects
            .filter { $0.branchRootId == project.branchRootId }
            .map(\.branchOrder)
            .max() ?? 0
        return AppStore.normalizedBranchBaseTitle(for: project, in: store.projects)
            + " · 分支 \(maxOrder + 1)"
    }

    private var renameDialogBinding: Binding<Bool> {
        Binding(
            get: { renamingBranch != nil },
            set: { if !$0 { renamingBranch = nil } }
        )
    }

    private var trashDialogBinding: Binding<Bool> {
        Binding(
            get: { trashingBranch != nil },
            set: { if !$0 { trashingBranch = nil } }
        )
    }

    private func canTrash(_ branch: Project) -> Bool {
        branch.id != project.id && branches.count > 1
    }

    private func beginRename(_ branch: Project) {
        renameText = branch.title
        renamingBranch = branch
    }

    private func commitRename() {
        guard let branch = renamingBranch else { return }
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingBranch = nil
        guard !trimmed.isEmpty else { return }
        store.rename(branch, to: trimmed)
        store.feedback.toast = "已重命名为「\(trimmed)」"
    }

    /// 新建平行分支：`duplicate` 按是否保留正文复制内容，并将副本关联至同一个分支根节点。
    private func createBranch(title: String, includeManuscript: Bool) -> Bool {
        let copy = store.duplicate(
            project,
            title: title,
            includeManuscript: includeManuscript
        )
        // 失败时 `duplicate` 返回原入参，通过 ID 区分操作结果。
        guard copy.id != project.id else { return false }
        store.feedback.toast = "已创建分支「\(copy.title)」"
        onOpen(copy)
        showingCreate = false
        dismiss()
        return true
    }
}

/// 新建分支的轻量表单：填写分支名称并选择是否保留现有正文。
private struct BranchCreateSheet: View {
    let onCreate: (String, Bool) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var includeManuscript = true
    @FocusState private var titleFocused: Bool

    init(
        initialTitle: String,
        onCreate: @escaping (String, Bool) -> Bool
    ) {
        self.onCreate = onCreate
        _title = State(initialValue: initialTitle)
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("分支名称", text: $title)
                        .focused($titleFocused)
                        .submitLabel(.done)
                        .onSubmit { confirm() }
                } header: {
                    AppSectionHeader(title: "分支名称")
                }

                Section {
                    Toggle("保留现有正文", isOn: $includeManuscript)
                    Text(
                        includeManuscript
                            ? "复制当前正文、章节与设定到新分支。"
                            : "仅保留设定与对话，新分支从空白正文开始。"
                    )
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
                } header: {
                    AppSectionHeader(title: "正文")
                }
            }
            .scrollContentBackground(.hidden)
            .groupedPageBackground()
            .navigationTitle("新建分支")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("创建并打开") { confirm() }
                        .disabled(trimmedTitle.isEmpty)
                }
            }
            .presentationDetents([.medium, .large])
        }
        .onAppear { titleFocused = true }
    }

    private func confirm() {
        guard !trimmedTitle.isEmpty else { return }
        if onCreate(trimmedTitle, includeManuscript) {
            dismiss()
        }
    }
}
