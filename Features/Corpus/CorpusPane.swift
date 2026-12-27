// 语料收集库面板：多库管理、条目增删改、分类/标签筛选与关键词搜索。

import CoreModelKit
import CoreNarrativeKit
import SwiftUI

struct CorpusPane: View {
    let store: AppStore
    let onPick: (CorpusEntry) -> Void

    @Environment(\.editorialPalette) private var palette

    @State private var activeLibraryID: String?
    @State private var query = CorpusQuery()
    @State private var activeSheet: CorpusSheet?
    @State private var pendingDelete: CorpusEntry?
    @State private var confirmingClearCurrent = false
    @State private var highlightCache = CorpusHighlightCache()
    /// 分类与标签候选集仅在当前库条目变更时重新计算，不随 body 求值重复执行。
    @State private var categories: [String] = []
    @State private var tags: [String] = []

    init(store: AppStore, onPick: @escaping (CorpusEntry) -> Void) {
        self.store = store
        self.onPick = onPick
    }

    private var libraries: [CorpusLibrary] {
        store.settings.corpusLibraries
    }

    private var activeLibrary: CorpusLibrary? {
        if let id = activeLibraryID,
           let library = libraries.first(where: { $0.id == id }) {
            return library
        }
        return libraries.first
    }

    private var activeEntries: [CorpusEntry] {
        activeLibrary?.entries ?? []
    }

    var body: some View {
        let filtered = query.filtered(activeEntries)
        let tokens = query.tokens
        List {
            librarySection
            if !libraries.isEmpty, !activeEntries.isEmpty {
                filterSection(matched: filtered.count)
            }
            contentSection(filtered, tokens: tokens)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .groupedPageBackground()
        .searchable(
            text: $query.keyword,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索"
        )
        .keyboardDismissOnScroll()
        .settingsFormColumn()
        .navigationTitle("语料收集库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .onChange(of: activeLibrary, initial: true) { _, library in
            rebuildFilterOptions(for: library)
        }
        .onDisappear {
            store.saveSettings()
        }
        .sheet(item: $activeSheet) { sheet in
            CorpusSheetDestination(
                sheet: sheet,
                store: store,
                activeLibrary: activeLibrary,
                activeLibraryID: $activeLibraryID,
                onUpsert: upsert,
                onSaveLibrary: saveLibrary
            )
        }
        .alert(deleteAlertTitle, isPresented: deleteAlertBinding) {
            Button("删除", role: .destructive) {
                if let entry = pendingDelete { delete(entry) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
        .alert(
            "清空「\(activeLibrary?.name ?? "当前语料库")」？",
            isPresented: $confirmingClearCurrent
        ) {
            Button("清空", role: .destructive) { clearActiveLibrary() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空当前语料库中的全部条目，库本身会保留。")
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                activeSheet = .extract
            } label: {
                Image(systemName: "sparkles")
            }
            .accessibilityLabel("AI 提取语料")
            .disabled(activeLibrary == nil)

            Button {
                activeSheet = .newEntry
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("新增语料")
            .disabled(activeLibrary == nil)

            if let current = activeLibrary, !current.entries.isEmpty {
                Button(role: .destructive) {
                    confirmingClearCurrent = true
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("清空当前语料库")
            }
        }
    }

    // MARK: - 语料库

    private var librarySection: some View {
        Section {
            CorpusLibraryMenuRow(
                libraries: libraries,
                activeLibrary: activeLibrary,
                onSelect: select,
                onManage: { activeSheet = .libraryManager }
            )

            if let library = activeLibrary {
                Toggle(isOn: libraryEnabledBinding(library)) {
                    Text("启用")
                }
                .controlSize(.small)
                .accessibilityLabel("启用「\(library.name)」")
            }
        } header: {
            AppSectionHeader(title: "语料库")
        }
    }

    // MARK: - 搜索与筛选

    private func filterSection(matched: Int) -> some View {
        Section {
            categoryFilterRow
            tagFilterRow
            if query.isActive {
                Button("清除筛选") {
                    query = CorpusQuery()
                }
            }
        } header: {
            AppSectionHeader(title: "筛选")
        } footer: {
            Text("命中 \(matched) 条 / 共 \(activeEntries.count) 条")
        }
    }

    private var categoryFilterRow: some View {
        CorpusFilterMenuRow(
            title: "分类",
            symbol: "square.grid.2x2",
            allTitle: "全部分类",
            optionPrefix: "",
            options: categories,
            selection: $query.category
        )
    }

    private var tagFilterRow: some View {
        CorpusFilterMenuRow(
            title: "标签",
            symbol: "tag",
            allTitle: "全部标签",
            optionPrefix: "#",
            options: tags,
            selection: $query.tag
        )
    }

    // MARK: - 列表

    @ViewBuilder
    private func contentSection(_ filtered: [CorpusEntry], tokens: [String]) -> some View {
        if libraries.isEmpty {
            Section {
                InlineEmptyState(
                    symbol: "books.vertical",
                    message: "还没有语料库",
                    actionTitle: "管理语料库"
                ) {
                    activeSheet = .libraryManager
                }
            }
        } else if activeEntries.isEmpty {
            Section {
                InlineEmptyState(
                    symbol: "text.quote",
                    message: "这个语料库还没有语料",
                    actionTitle: "新增语料"
                ) {
                    activeSheet = .newEntry
                }
            }
        } else if filtered.isEmpty {
            Section {
                InlineEmptyState(
                    symbol: "magnifyingglass",
                    message: "没有匹配的语料",
                    actionTitle: "清除筛选"
                ) {
                    query = CorpusQuery()
                }
            }
        } else {
            Section {
                ForEach(filtered) { entry in
                    row(entry, tokens: tokens)
                }
            }
        }
    }

    private func row(_ entry: CorpusEntry, tokens: [String]) -> some View {
        CorpusEntryRow(
            entry: entry,
            highlighted: highlightCache.highlight(entry: entry, tokens: tokens, palette: palette),
            onEdit: { activeSheet = .edit(entry) },
            onPick: { onPick(entry) },
            onDelete: { pendingDelete = entry }
        )
    }

    // MARK: - 动作

    private func select(_ library: CorpusLibrary) {
        activeLibraryID = library.id
        query = CorpusQuery()
    }

    private func rebuildFilterOptions(for library: CorpusLibrary?) {
        let entries = library?.entries ?? []

        var seenCategories = Set<String>()
        var nextCategories: [String] = []
        for entry in entries where !entry.category.isEmpty {
            if seenCategories.insert(entry.category).inserted {
                nextCategories.append(entry.category)
            }
        }
        categories = nextCategories.sorted()

        var seenTags = Set<String>()
        var nextTags: [String] = []
        for entry in entries {
            for tag in entry.tags where !tag.isEmpty {
                if seenTags.insert(tag).inserted {
                    nextTags.append(tag)
                }
            }
        }
        tags = nextTags.sorted()
    }

    private func libraryEnabledBinding(_ library: CorpusLibrary) -> Binding<Bool> {
        Binding(
            get: { library.enabled },
            set: { enabled in
                var updated = library
                updated.enabled = enabled
                saveLibrary(updated)
            }
        )
    }

    private func upsert(_ entry: CorpusEntry) {
        guard let library = activeLibrary else { return }
        var updatedLibrary = library
        if let index = updatedLibrary.entries.firstIndex(where: { $0.id == entry.id }) {
            updatedLibrary.entries[index] = entry
        } else {
            updatedLibrary.entries.append(entry)
        }
        saveLibrary(updatedLibrary)
    }

    private func delete(_ entry: CorpusEntry) {
        guard let library = activeLibrary else { return }
        var updatedLibrary = library
        updatedLibrary.entries.removeAll { $0.id == entry.id }
        let textKey = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !textKey.isEmpty {
            let hash = ContentHash.of(textKey)
            if !updatedLibrary.deletedTextKeys.contains(hash) {
                updatedLibrary.deletedTextKeys.append(hash)
            }
        }
        saveLibrary(updatedLibrary)
    }

    private func clearActiveLibrary() {
        guard let library = activeLibrary else { return }
        var updatedLibrary = library
        updatedLibrary.entries = []
        updatedLibrary.deletedTextKeys = []
        saveLibrary(updatedLibrary)
        store.feedback.toast = "已清空「\(library.name)」"
    }

    private func saveLibrary(_ library: CorpusLibrary) {
        store.updateSettings { settings in
            if let index = settings.corpusLibraries.firstIndex(where: { $0.id == library.id }) {
                settings.corpusLibraries[index] = library
            } else {
                settings.corpusLibraries.append(library)
            }
        }
    }

    private var deleteAlertTitle: String {
        let title = pendingDelete?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "删除此语料？" : "删除「\(title)」？"
    }

    private var deleteAlertBinding: Binding<Bool> {
        Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )
    }

    /// 新增条目、编辑条目、AI 提取、语料库管理共用一个 sheet。
    enum CorpusSheet: Identifiable {
        case newEntry
        case edit(CorpusEntry)
        case libraryManager
        case extract

        var id: String {
            switch self {
            case .newEntry: "new"
            case .edit(let entry): entry.id
            case .libraryManager: "libraries"
            case .extract: "extract"
            }
        }
    }
}

private struct CorpusLibraryMenuRow: View {
    let libraries: [CorpusLibrary]
    let activeLibrary: CorpusLibrary?
    let onSelect: (CorpusLibrary) -> Void
    let onManage: () -> Void

    var body: some View {
        Menu {
            ForEach(libraries) { library in
                Button {
                    onSelect(library)
                } label: {
                    libraryOptionLabel(library)
                }
            }
            if !libraries.isEmpty { Divider() }
            Button(action: onManage) {
                Label("管理语料库…", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: Theme.Spacing.s) {
                SettingsLabelRow(
                    title: activeLibrary?.name ?? "还没有语料库",
                    detail: activeLibrary.map { "\($0.entries.count) 条" }
                )
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func libraryOptionLabel(_ library: CorpusLibrary) -> some View {
        if library.id == activeLibrary?.id {
            Label(library.name, systemImage: "checkmark")
        } else {
            Text(library.name)
        }
    }
}

// MARK: - 筛选行

/// 分类与标签通用筛选行：下拉菜单中选择某项，再次选择同一项则取消选中。
private struct CorpusFilterMenuRow: View {
    let title: String
    let symbol: String
    let allTitle: String
    let optionPrefix: String
    let options: [String]
    @Binding var selection: String?

    @Environment(\.editorialPalette) private var palette

    private var displayValue: String {
        selection.map { optionPrefix + $0 } ?? allTitle
    }

    var body: some View {
        Menu {
            Button(allTitle) { selection = nil }
            ForEach(options, id: \.self) { option in
                Button {
                    selection = selection == option ? nil : option
                } label: {
                    optionLabel(option)
                }
            }
        } label: {
            HStack(spacing: Theme.Spacing.m) {
                Label(title, systemImage: symbol)
                    .font(Theme.label)
                    .foregroundStyle(.primary)
                Spacer(minLength: Theme.Spacing.s)
                Text(displayValue)
                    .font(Theme.label)
                    .foregroundStyle(selection == nil ? Color.secondary : palette.accent)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
    }

    @ViewBuilder
    private func optionLabel(_ option: String) -> some View {
        if selection == option {
            Label(optionPrefix + option, systemImage: "checkmark")
        } else {
            Text(optionPrefix + option)
        }
    }
}

// MARK: - 行内容

/// 单条语料项：点击编辑，左滑支持取用或删除，长按菜单提供取用、编辑与删除。
private struct CorpusEntryRow: View {
    let entry: CorpusEntry
    let highlighted: CorpusRowHighlight
    let onEdit: () -> Void
    let onPick: () -> Void
    let onDelete: () -> Void

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        Button {
            onEdit()
        } label: {
            CorpusRowContent(entry: entry, highlighted: highlighted)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                onPick()
            } label: {
                Label("取用", systemImage: "plus.circle")
            }
            .tint(palette.accent)
        }
        .contextMenu {
            Button {
                onPick()
            } label: {
                Label("取用", systemImage: "plus.circle")
            }
            Button {
                onEdit()
            } label: {
                Label("编辑", systemImage: "square.and.pencil")
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}

/// 单条语料的展示。高亮文本按条目、搜索词与主题缓存，滚动重绘直接复用。
private struct CorpusRowContent: View {
    let entry: CorpusEntry
    let highlighted: CorpusRowHighlight

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(highlighted.title)
                .font(Theme.label)
                .foregroundStyle(.primary)
                .lineLimit(2)

            HStack(spacing: Theme.Spacing.s) {
                if !entry.category.isEmpty {
                    Text(highlighted.category)
                        .font(Theme.badge)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Theme.Spacing.s)
                        .padding(.vertical, Theme.Spacing.xs)
                        .background(Capsule().fill(palette.accentSoft))
                }
                if !entry.source.isEmpty {
                    Text("来源 \(entry.source)")
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            if !entry.text.isEmpty {
                Text(highlighted.body)
                    .font(Theme.reply)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !highlighted.tags.isEmpty {
                tagsRow(highlighted.tags)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tagsRow(_ tags: [CorpusTagPill]) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(tags) { pill in
                Text(pill.text)
                    .font(Theme.badge)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.s)
                    .padding(.vertical, Theme.Spacing.xs)
                    .background(
                        Capsule().fill(pill.matched ? palette.accentSoft : Theme.field)
                    )
            }
        }
    }

    static func highlight(
        _ entry: CorpusEntry,
        tokens: [String],
        palette: EditorialPalette
    ) -> CorpusRowHighlight {
        CorpusRowHighlight(
            title: CorpusHighlight.attributed(
                entry.title.isEmpty ? "未命名语料" : entry.title,
                tokens: tokens,
                accent: palette.accent,
                accentSoft: palette.accentSoft
            ),
            category: CorpusHighlight.attributed(
                entry.category,
                tokens: tokens,
                accent: palette.accent,
                accentSoft: palette.accentSoft
            ),
            body: CorpusHighlight.attributed(
                entry.text,
                tokens: tokens,
                accent: palette.accent,
                accentSoft: palette.accentSoft
            ),
            tags: tagPills(for: entry.tags, tokens: tokens, palette: palette)
        )
    }

    /// 单个标签胶囊视图。ID 采用「标签名与索引」：导入的历史数据可能包含重复标签，
    /// 附带索引可保证 ForEach 的 ID 唯一，避免与名称形如「a#1」的标签产生 ID 冲突。
    private static func tagPills(
        for tags: [String],
        tokens: [String],
        palette: EditorialPalette
    ) -> [CorpusTagPill] {
        var occurrences: [String: Int] = [:]
        return tags.prefix(5).map { tag in
            let occurrence = occurrences[tag, default: 0]
            occurrences[tag] = occurrence + 1
            return CorpusTagPill(
                id: "\(tag)#\(occurrence)",
                text: CorpusHighlight.attributed(
                    "#" + tag,
                    tokens: tokens,
                    accent: palette.accent,
                    accentSoft: palette.accentSoft
                ),
                matched: CorpusHighlight.containsMatch(tag, tokens: tokens)
            )
        }
    }
}

private struct CorpusTagPill: Identifiable {
    let id: String
    let text: AttributedString
    let matched: Bool
}

private struct CorpusRowHighlight {
    let title: AttributedString
    let category: AttributedString
    let body: AttributedString
    let tags: [CorpusTagPill]
}

/// 有界行高亮缓存：使用 `NSCache` 按条目内容哈希、关键词与主题自动驱逐，避免无限驻留内存。
private final class CorpusHighlightCache {
    private final class BoxedHighlight {
        let signature: String
        let value: CorpusRowHighlight

        init(signature: String, value: CorpusRowHighlight) {
            self.signature = signature
            self.value = value
        }
    }

    private let cache: NSCache<NSString, BoxedHighlight> = {
        let cache = NSCache<NSString, BoxedHighlight>()
        cache.countLimit = 256
        return cache
    }()

    func highlight(entry: CorpusEntry, tokens: [String], palette: EditorialPalette) -> CorpusRowHighlight {
        if tokens.isEmpty {
            return CorpusRowContent.highlight(entry, tokens: tokens, palette: palette)
        }
        let rawSignature = [
            palette.theme.rawValue,
            tokens.joined(separator: "\u{1F}"),
            entry.title,
            entry.text,
            entry.category,
            entry.tags.joined(separator: "\u{1F}"),
        ].joined(separator: "|")
        let signature = ContentHash.of(rawSignature)
        let key = entry.id as NSString
        if let cached = cache.object(forKey: key), cached.signature == signature {
            return cached.value
        }
        let value = CorpusRowContent.highlight(entry, tokens: tokens, palette: palette)
        cache.setObject(BoxedHighlight(signature: signature, value: value), forKey: key)
        return value
    }
}
