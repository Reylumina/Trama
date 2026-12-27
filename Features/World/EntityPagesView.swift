// 档案列表页：按人物、地点、物件、世界观分组展示，支持搜索、筛选、手动增删改与正文提取。

import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import SwiftUI

private final class EntityExtractTaskToken {
    var value: UUID?
}

struct EntityPagesView: View {
    @Environment(AppStore.self) private var store
    let session: ProjectSession
    var embeddedInWorld: Bool = false
    var externalSelectedKind: Binding<EntityKind?>? = nil
    var externalCreateTrigger: Int = 0
    var isExtractingExternal: Bool = false
    var onExtractEntities: (() -> Void)? = nil

    @State private var sortedEntities: [EntityPage] = []
    @State private var factCountsByEntity: [String: Int] = [:]
    @State private var beliefCountsByEntity: [String: Int] = [:]
    @State private var searchText = ""
    @State private var localSelectedKind: EntityKind?
    @State private var showingCreateSheet = false
    @State private var pendingDeletePage: EntityPage?
    @State private var isExtracting = false
    @State private var errorMessage: String?
    #if DEBUG
    @State private var launchEntityID: String?
    @State private var didApplyLaunchEntityPage = false
    #endif

    private let allKinds: [EntityKind] = EntityKind.allCases

    private var activeSelectedKind: EntityKind? {
        externalSelectedKind?.wrappedValue ?? localSelectedKind
    }

    private func setSelectedKind(_ kind: EntityKind?) {
        if let externalSelectedKind {
            externalSelectedKind.wrappedValue = kind
        } else {
            localSelectedKind = kind
        }
    }

    private var hasManuscriptContent: Bool {
        session.manuscriptCharacterCount > 0 || session.bodyPageCount > 0
    }

    private var hasEntities: Bool {
        !sortedEntities.isEmpty
    }

    var body: some View {
        Group {
            if embeddedInWorld {
                embeddedContent
            } else {
                standaloneContent
            }
        }
        .groupedPageBackground()
        .sheet(isPresented: $showingCreateSheet) {
            EntityPageEditorSheet(
                session: session,
                initialKind: activeSelectedKind ?? .character
            )
        }
        .deleteConfirmationDialog(
            { "删除档案「\($0.name)」？" },
            item: $pendingDeletePage
        ) { target in
            if session.narrative.deleteEntityPage(id: target.id) {
                store.feedback.toast = "已删除档案"
            } else {
                store.feedback.reportError("无法删除档案，当前账本不可写入或档案已不存在")
            }
        }
        .task(id: session.narrative.revision) {
            reloadState()
            #if DEBUG
            applyLaunchEntityPageIfNeeded()
            #endif
        }
        .onChange(of: externalCreateTrigger) { _, _ in
            showingCreateSheet = true
        }
        .narrativeErrorAlert($errorMessage, title: "操作失败")
        #if DEBUG
        .navigationDestination(item: $launchEntityID) { id in
            EntityPageDetailView(session: session, entityID: id)
        }
        #endif
    }

    private var embeddedContent: some View {
        VStack(spacing: 0) {
            if hasEntities || !searchText.isEmpty {
                InlineSearchField(placeholder: "搜索名称、别名或摘要", text: $searchText)
                    .padding(.horizontal, Theme.Spacing.l)
                    .padding(.bottom, Theme.Spacing.xs)
            }
            entityList
        }
    }

    private var standaloneContent: some View {
        entityList
            .searchable(text: $searchText, prompt: "搜索名称、别名或摘要")
            .navigationTitle("档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { standaloneToolbar }
    }

    private var entityList: some View {
        List {
            if !embeddedInWorld && isExtracting {
                Section {
                    AppStatusLine(kind: .progress, text: "正在从正文提取档案…")
                }
            }
            entitiesSections
            sharedUniverseSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .keyboardDismissOnScroll()
    }

    private var sharedUniverseSection: some View {
        let enabledCount = store.settings.enabledUniverseEntries(
            for: session.enabledUniverseEntryIDs
        ).count
        let totalCount = store.settings.universeEntries.count
        let detail = totalCount == 0 ? "暂无词条" : "本书启用 \(enabledCount) / \(totalCount)"
        return Section {
            NavigationLink {
                UniversePane(store: store, session: session)
                    .navigationTitle("共享宇宙")
            } label: {
                SettingsLabelRow(
                    title: "共享宇宙世界书",
                    detail: detail
                )
            }
        } header: {
            AppSectionHeader(title: "跨书共享世界观")
        } footer: {
            Text("本书独立档案与跨书共享世界观词条统一在此管理；词条会在生成时按需注入静态前缀。")
                .font(Theme.metadata)
        }
    }

    private var kindSelectionBinding: Binding<EntityKind?> {
        Binding(
            get: { activeSelectedKind },
            set: { setSelectedKind($0) }
        )
    }

    @ToolbarContentBuilder
    private var standaloneToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            kindFilterMenu
            addEntityMenu
        }
    }

    private var kindFilterMenu: some View {
        Menu {
            Picker("按分类筛选", selection: kindSelectionBinding) {
                Text("全部").tag(EntityKind?.none)
                ForEach(allKinds, id: \.rawValue) { kind in
                    Text(WorldAuditTools.entityKindLabel(kind))
                        .tag(EntityKind?.some(kind))
                }
            }
        } label: {
            Image(
                systemName: activeSelectedKind == nil
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .accessibilityLabel("按分类筛选")
    }

    private var addEntityMenu: some View {
        Menu {
            Button("新建档案", systemImage: "plus") {
                showingCreateSheet = true
            }
            Button("从正文提取档案", systemImage: "arrow.clockwise") {
                triggerExtractFromManuscript()
            }
            .disabled(isExtracting || isExtractingExternal || !hasManuscriptContent)
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("添加档案")
    }

    private var filteredEntities: [EntityPage] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sortedEntities.filter { page in
            if let kind = activeSelectedKind, page.kind != kind {
                return false
            }
            guard !query.isEmpty else { return true }
            return page.name.lowercased().contains(query)
                || page.aliases.contains(where: { $0.lowercased().contains(query) })
                || page.triggerKeywords.contains(where: { $0.lowercased().contains(query) })
                || page.summary.lowercased().contains(query)
                || page.identity.lowercased().contains(query)
        }
    }

    @ViewBuilder
    private var entitiesSections: some View {
        let filtered = filteredEntities
        if filtered.isEmpty {
            Section {
                emptyStateView
            }
        } else if let selected = activeSelectedKind {
            selectedKindSection(for: selected, pages: filtered)
        } else {
            ForEach(allKinds, id: \.rawValue) { kind in
                kindGroupSection(for: kind, filtered: filtered)
            }
        }
    }

    private func selectedKindSection(for kind: EntityKind, pages: [EntityPage]) -> some View {
        Section {
            entityRows(for: pages)
        } header: {
            HStack {
                AppSectionHeader(
                    title: "\(WorldAuditTools.entityKindLabel(kind))（\(pages.count)）"
                )
                Spacer(minLength: 0)
                Button("显示全部") {
                    clearKindFilter()
                }
                .font(Theme.metadata)
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func kindGroupSection(for kind: EntityKind, filtered: [EntityPage]) -> some View {
        let group = filtered.filter { $0.kind == kind }
        if !group.isEmpty {
            Section {
                entityRows(for: group)
            } header: {
                AppSectionHeader(
                    title: "\(WorldAuditTools.entityKindLabel(kind))（\(group.count)）"
                )
            }
        }
    }

    private func clearKindFilter() {
        withAnimation(Theme.motionSelection) {
            setSelectedKind(nil)
        }
    }

    private func entityRows(for pages: [EntityPage]) -> some View {
        ForEach(pages) { page in
            NavigationLink {
                EntityPageDetailView(session: session, entityID: page.id)
            } label: {
                EntityPageRowView(
                    page: page,
                    factCount: factCountsByEntity[page.id] ?? 0,
                    beliefCount: beliefCountsByEntity[page.id] ?? 0
                )
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("删除", role: .destructive) {
                    pendingDeletePage = page
                }
                Button(page.enabled ? "停用" : "启用") {
                    toggleEnabled(for: page)
                }
                .tint(page.enabled ? AppTone.warning.color : AppTone.success.color)
            }
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        let cleanSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSearch.isEmpty {
            InlineEmptyState(
                symbol: "magnifyingglass",
                message: "没有匹配的档案。"
            )
        } else if activeSelectedKind != nil {
            InlineEmptyState(
                symbol: "line.3.horizontal.decrease.circle",
                message: "当前分类下暂无档案。",
                actionTitle: "显示全部",
                action: { setSelectedKind(nil) }
            )
        } else if hasManuscriptContent {
            InlineEmptyState(
                symbol: "person.2.crop.square.stack",
                message: "暂无档案，可同步正文或手动新建。",
                actionTitle: "同步正文到世界",
                action: { triggerExtractFromManuscript() }
            )
        } else {
            InlineEmptyState(
                symbol: "person.2.crop.square.stack",
                message: "暂无档案。",
                actionTitle: "新建档案",
                action: { showingCreateSheet = true }
            )
        }
    }

    private func toggleEnabled(for page: EntityPage) {
        var updated = page
        updated.enabled.toggle()
        updated.updatedAt = Date()
        if session.narrative.saveEntityPage(updated, isReplacement: true) {
            store.feedback.showToast(updated.enabled ? "已启用「\(updated.name)」" : "已停用「\(updated.name)」")
        } else {
            store.feedback.reportError("保存失败，当前账本暂不可写入")
        }
    }

    private func triggerExtractFromManuscript() {
        if let onExtractEntities {
            onExtractEntities()
            return
        }
        guard !isExtracting, !isExtractingExternal else { return }
        let projectID = session.project.id
        let tokenBox = EntityExtractTaskToken()
        let task = Task { @MainActor in
            await self.extractFromManuscript()
            if let token = tokenBox.value {
                self.store.sessionRegistry.finishWorldTask(for: projectID, token: token)
            }
        }
        tokenBox.value = store.sessionRegistry.registerWorldTask(task, for: projectID)
    }

    private func extractFromManuscript() async {
        guard !isExtracting else { return }
        isExtracting = true
        defer { isExtracting = false }
        do {
            let result = try await WorldAuditTools.refreshEntitiesFromManuscript(
                session: session,
                store: store,
                targetKind: activeSelectedKind
            )
            if result.added == 0 && result.updated == 0 {
                store.feedback.toast = "未发现新的档案变更"
            } else {
                store.feedback.toast = "已更新档案：新增 \(result.added) 项，更新 \(result.updated) 项"
            }
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func reloadState() {
        do {
            let state = try WorldAuditTools.loadState(session: session, store: store)

            var factCounts: [String: Int] = [:]
            for fact in state.activeFacts.values where !fact.isRetracted {
                factCounts[fact.entityID, default: 0] += 1
            }
            var beliefCounts: [String: Int] = [:]
            for belief in state.epistemicBeliefs.values where !belief.isRetracted {
                beliefCounts[belief.characterID, default: 0] += 1
            }
            factCountsByEntity = factCounts
            beliefCountsByEntity = beliefCounts

            sortedEntities = state.entityPages.values.sorted { lhs, rhs in
                if lhs.conflictWarnings.count != rhs.conflictWarnings.count {
                    return lhs.conflictWarnings.count > rhs.conflictWarnings.count
                }
                if lhs.enabled != rhs.enabled {
                    return lhs.enabled && !rhs.enabled
                }
                let leftScore = richnessScore(lhs, factCounts: factCounts, beliefCounts: beliefCounts)
                let rightScore = richnessScore(rhs, factCounts: factCounts, beliefCounts: beliefCounts)
                if leftScore != rightScore {
                    return leftScore > rightScore
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func richnessScore(
        _ page: EntityPage,
        factCounts: [String: Int],
        beliefCounts: [String: Int]
    ) -> Int {
        let facts = factCounts[page.id] ?? 0
        let beliefs = beliefCounts[page.id] ?? 0
        let hasSummary = !page.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasIdentity = !page.identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return facts + beliefs + (hasSummary ? 1 : 0) + (hasIdentity ? 1 : 0)
    }

    #if DEBUG
    private func applyLaunchEntityPageIfNeeded() {
        guard !didApplyLaunchEntityPage, LaunchArguments.opensEntityPage else { return }
        didApplyLaunchEntityPage = true
        if let first = filteredEntities.first ?? sortedEntities.first {
            launchEntityID = first.id
        }
    }
    #endif
}

private struct EntityPageRowView: View {
    let page: EntityPage
    let factCount: Int
    let beliefCount: Int

    private var previewText: String {
        let cleanSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSummary.isEmpty { return cleanSummary }
        let cleanIdentity = page.identity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanIdentity.isEmpty { return cleanIdentity }
        return page.aliases.isEmpty ? "" : "别名：" + page.aliases.joined(separator: "、")
    }

    private var countsText: String? {
        let visibleBeliefs = page.kind == .character || beliefCount > 0 ? beliefCount : 0
        var parts: [String] = []
        if factCount > 0 { parts.append("\(factCount) 事实") }
        if visibleBeliefs > 0 { parts.append("\(visibleBeliefs) 认知") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            headerRow
            if !previewText.isEmpty {
                Text(previewText)
                    .font(Theme.labelSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private var headerRow: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text(page.name)
                .font(Theme.labelEmphasis)
                .foregroundStyle(.primary)
                .lineLimit(1)
            if page.isLocked {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("已锁定基础设定")
            }
            if page.kind == .lore, page.activationMode == .always {
                StatusPill(text: "常驻", tone: .accent)
            }
            if !page.enabled {
                StatusPill(text: "已停用", tone: .neutral)
            }
            Spacer(minLength: 0)
            trailingStatus
        }
    }

    @ViewBuilder
    private var trailingStatus: some View {
        if !page.conflictWarnings.isEmpty {
            StatusPill(
                text: "\(page.conflictWarnings.count) 条待确认",
                tone: .warning
            )
        } else if let countsText {
            Text(countsText)
                .font(Theme.numericSmall)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }
}
