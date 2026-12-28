// 宇宙面板：跨项目共享的全局预设、共享世界书与技能配置。
// 数据归属于全局层级，独立于特定书籍项目，各书按需配置启用范围。

import CoreNarrativeKit
import SwiftUI

struct UniversePane: View {
    let store: AppStore
    /// 当前项目会话：若提供则修改项目内 enabledUniverseEntryIDs，缺省时作用于全局开关。
    var session: ProjectSession? = nil

    @State private var isCreating = false
    @State private var draftTitle = ""
    @State private var draftBody = ""
    @State private var draftKind: UniverseEntry.Kind = .worldbook
    @State private var pendingDelete: UniverseEntry?
    @State private var confirmingDiscardDraft = false

    private var hasEntries: Bool {
        !store.settings.universeEntries.isEmpty
    }

    private var trimmedDraftTitle: String {
        draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasDraftChanges: Bool {
        !trimmedDraftTitle.isEmpty || !draftBody.isEmpty
    }

    var body: some View {
        Group {
            if !hasEntries {
                EmptyStateView(
                    symbol: AppDestination.universe.symbol,
                    title: "还没有宇宙资料",
                    actionTitle: "新建宇宙资料",
                    action: startCreating
                )
            } else {
                list
            }
        }
        // 占满空间以居中空状态。
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupedPageBackground()
        .settingsFormColumn()
        .navigationDestination(for: UniverseEntry.self) { entry in
            editor(for: entry)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    startCreating()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建宇宙资料")
            }
        }
        .sheet(isPresented: $isCreating) {
            creationSheet
        }
        .alert(deleteAlertTitle, isPresented: deleteBinding) {
            Button("删除", role: .destructive) {
                if let entry = pendingDelete { delete(entry) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
    }

    private var deleteAlertTitle: String {
        let title = pendingDelete?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "删除此资料？" : "删除「\(title)」？"
    }

    // MARK: - 列表

    /// 按类型分组后每组仅排序一次，避免在 body 求值时重复全量排序。
    private var sections: [UniverseSectionGroup] {
        let grouped = Dictionary(grouping: store.settings.universeEntries, by: \.kind)
        return UniverseEntry.Kind.allCases.compactMap { kind in
            guard let group = grouped[kind], !group.isEmpty else { return nil }
            return UniverseSectionGroup(
                kind: kind,
                entries: group.sorted { $0.updatedAt > $1.updatedAt }
            )
        }
    }

    private var list: some View {
        List {
            ForEach(sections) { section in
                sectionView(for: section)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private func sectionView(for section: UniverseSectionGroup) -> some View {
        Section {
            ForEach(section.entries) { entry in
                UniverseEntryRow(
                    entry: entry,
                    isBookEnabled: isEnabled(entry),
                    onToggle: { on in toggle(entry, on: on) },
                    onDelete: { pendingDelete = entry }
                )
            }
        } header: {
            AppSectionHeader(title: section.kind.displayName)
        }
    }

    // MARK: - 编辑

    private func editor(for entry: UniverseEntry) -> some View {
        UniverseEntryEditor(entry: entry) { updated in
            upsert(updated)
        }
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var creationSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    UniverseEntryFields(
                        kind: $draftKind,
                        title: $draftTitle,
                        bodyText: $draftBody
                    )
                }
                .padding(.horizontal, Theme.Spacing.l)
                .padding(.vertical, Theme.Spacing.m)
            }
            .pageBackground()
            .keyboardDismissOnScroll()
            .navigationTitle("新建宇宙资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { creationToolbar }
            .discardChangesDialog(isPresented: $confirmingDiscardDraft, hasChanges: hasDraftChanges) {
                isCreating = false
            }
        }
    }

    @ToolbarContentBuilder
    private var creationToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            SheetCloseButton(action: handleCreationCancel)
        }
        ToolbarItem(placement: .confirmationAction) {
            SheetConfirmButton(
                title: "保存",
                isEnabled: !trimmedDraftTitle.isEmpty,
                action: saveDraftEntry
            )
        }
    }

    private func handleCreationCancel() {
        if hasDraftChanges {
            confirmingDiscardDraft = true
        } else {
            isCreating = false
        }
    }

    private func saveDraftEntry() {
        guard !trimmedDraftTitle.isEmpty else { return }
        let entry = UniverseEntry(title: trimmedDraftTitle, body: draftBody, kind: draftKind)
        upsert(entry)
        if let session, !session.enabledUniverseEntryIDs.contains(entry.id) {
            session.enabledUniverseEntryIDs.append(entry.id)
            session.scheduleSave()
        }
        isCreating = false
    }

    // MARK: - 动作

    private func startCreating() {
        draftTitle = ""
        draftBody = ""
        draftKind = .worldbook
        isCreating = true
    }

    private func upsert(_ entry: UniverseEntry) {
        var isUpdate = false
        store.updateSettings { settings in
            if let index = settings.universeEntries.firstIndex(where: { $0.id == entry.id }) {
                var updated = entry
                updated.updatedAt = Date()
                settings.universeEntries[index] = updated
                isUpdate = true
            } else {
                settings.universeEntries.append(entry)
            }
        }
        store.feedback.showToast(isUpdate ? "已保存" : "已新建「\(entry.title)」")
    }

    private func delete(_ entry: UniverseEntry) {
        store.updateSettings { settings in
            settings.universeEntries.removeAll { $0.id == entry.id }
            settings.enabledUniverseEntryIDs.removeAll { $0 == entry.id }
        }
        if let session {
            session.enabledUniverseEntryIDs.removeAll { $0 == entry.id }
            session.scheduleSave()
        }
        store.feedback.toast = "已删除"
    }

    private func isEnabled(_ entry: UniverseEntry) -> Bool {
        if let session {
            return session.enabledUniverseEntryIDs.contains(entry.id)
        }
        return store.settings.enabledUniverseEntryIDs.contains(entry.id)
    }

    private func toggle(_ entry: UniverseEntry, on: Bool) {
        if let session {
            var ids = session.enabledUniverseEntryIDs
            if on {
                if !ids.contains(entry.id) { ids.append(entry.id) }
            } else {
                ids.removeAll { $0 == entry.id }
            }
            session.enabledUniverseEntryIDs = ids
            session.scheduleSave()
            return
        }
        store.updateSettings { settings in
            if on {
                if !settings.enabledUniverseEntryIDs.contains(entry.id) {
                    settings.enabledUniverseEntryIDs.append(entry.id)
                }
            } else {
                settings.enabledUniverseEntryIDs.removeAll { $0 == entry.id }
            }
        }
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }
}

/// 宇宙资料编辑视图：支持编辑标题、内容与所属分类。
private struct UniverseEntryEditor: View {
    let entry: UniverseEntry
    let onSave: (UniverseEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var bodyText: String
    @State private var kind: UniverseEntry.Kind
    @State private var enabled: Bool
    @State private var saved = false

    init(entry: UniverseEntry, onSave: @escaping (UniverseEntry) -> Void) {
        self.entry = entry
        self.onSave = onSave
        _title = State(initialValue: entry.title)
        _bodyText = State(initialValue: entry.body)
        _kind = State(initialValue: entry.kind)
        _enabled = State(initialValue: entry.enabled)
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasChanges: Bool {
        trimmedTitle != entry.title
            || bodyText != entry.body
            || kind != entry.kind
            || enabled != entry.enabled
    }

    private func save() {
        guard !trimmedTitle.isEmpty else { return }
        var updated = entry
        updated.title = trimmedTitle
        updated.body = bodyText
        updated.kind = kind
        updated.enabled = enabled
        onSave(updated)
        saved = true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                UniverseEntryFields(
                    kind: $kind,
                    title: $title,
                    bodyText: $bodyText
                )
                Toggle("全局启用", isOn: $enabled)
                    .padding(.horizontal, Theme.Spacing.m)
                    .padding(.vertical, Theme.Spacing.s)
                    .background(
                        Theme.field,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous)
                    )
            }
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.vertical, Theme.Spacing.m)
        }
        .pageBackground()
        .keyboardDismissOnScroll()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                SheetConfirmButton(title: "保存", isEnabled: !trimmedTitle.isEmpty) {
                    save()
                    dismiss()
                }
            }
        }        .onDisappear {
            // 返回上一级时自动保存未落盘的有效改动。
            guard !saved, hasChanges, !trimmedTitle.isEmpty else { return }
            save()
        }
    }
}

private struct UniverseEntryRow: View {
    let entry: UniverseEntry
    let isBookEnabled: Bool
    let onToggle: (Bool) -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.m) {
            Toggle("", isOn: Binding(
                get: { entry.enabled && isBookEnabled },
                set: onToggle
            ))
            .labelsHidden()
            .controlSize(.small)
            .disabled(!entry.enabled)
            .accessibilityLabel("本书启用「\(entry.title)」")

            NavigationLink(value: entry) {
                entryLabel
            }
        }
        .frame(minHeight: Theme.Layout.rowContentHeight)
        .themeAnimation(Theme.motionSelection, value: entry.enabled)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive, action: onDelete) {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var entryLabel: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.xs) {
                Text(entry.title)
                    .font(Theme.label)
                if !entry.enabled {
                    StatusPill(text: "已停用", tone: .warning)
                }
            }
            if !entry.body.isEmpty {
                Text(entry.body)
                    .font(Theme.labelSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

private struct UniverseSectionGroup: Identifiable {
    let kind: UniverseEntry.Kind
    let entries: [UniverseEntry]

    var id: UniverseEntry.Kind { kind }
}

/// 新建与编辑共用的字段区：类型、标题、内容。
private struct UniverseEntryFields: View {
    @Binding var kind: UniverseEntry.Kind
    @Binding var title: String
    @Binding var bodyText: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            kindPickerSection

            AppTextField(
                title: "标题",
                text: $title,
                placeholder: "通用叙事视角约定"
            )

            AppTextArea(
                title: "内容",
                text: $bodyText,
                placeholder: "内容",
                minLines: 6,
                maxLines: 12
            )
        }
    }

    private var kindPickerSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            AppSectionHeader(title: "类型")
            Picker("类型", selection: $kind) {
                ForEach(UniverseEntry.Kind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.menu)
        }
    }
}
