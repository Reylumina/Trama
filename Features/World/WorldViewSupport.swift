// 叙事管理页面共用状态读取、领域映射与统一错误弹窗修饰器。

import CoreModelKit
import Foundation
import SwiftUI

@MainActor
enum WorldViewSupport {

    static func loadState(
        session: ProjectSession,
        store: AppStore
    ) throws -> NarrativeSnapshot {
        let workspace = session.ensureNarrativeState()
        return workspace.currentState()
    }

    static func authorityLabel(_ authority: AuthorityRank) -> String {
        switch authority {
        case .authorDirective: "手动设定"
        case .canonProseQuote: "正文记录"
        case .inferredByAI: "自动提取"
        }
    }

    static func authorityTone(_ authority: AuthorityRank) -> AppTone {
        switch authority {
        case .authorDirective: .accent
        case .canonProseQuote: .success
        case .inferredByAI: .warning
        }
    }

    static func entityKindLabel(_ kind: EntityKind) -> String {
        kind.displayName
    }

    enum EntityRefreshError: LocalizedError {
        case emptyManuscript
        case emptyInput

        var errorDescription: String? {
            switch self {
            case .emptyManuscript: "当前正文为空，暂无可用于提取档案的内容。"
            case .emptyInput: "当前文本为空，暂无可用于提取档案的内容。"
            }
        }
    }

    static func refreshEntitiesFromManuscript(
        session: ProjectSession,
        store: AppStore,
        targetKind: EntityKind? = nil
    ) async throws -> (added: Int, updated: Int) {
        let projectID = session.project.id
        let canReadByPage = session.canReadByPage
        let pageCount = session.bodyPageCount
        let fileStore = store.fileStore
        let fallbackManuscript = (canReadByPage && pageCount > 0) ? nil : session.manuscript

        let manuscriptTail = await Task.detached(priority: .userInitiated) {
            let pages = ProjectSession.loadManuscriptPages(
                projectID: projectID,
                canReadByPage: canReadByPage,
                bodyPageCount: pageCount,
                fileStore: fileStore,
                fallbackManuscript: fallbackManuscript
            )
            let combined = pages.suffix(3).joined()
            return PromptComposer.codePointTail(combined, limit: 6_000)
        }.value

        guard !manuscriptTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EntityRefreshError.emptyManuscript
        }
        return try await refreshEntitiesFromText(
            manuscriptTail,
            session: session,
            store: store,
            targetKind: targetKind
        )
    }

    static func refreshEntitiesFromText(
        _ text: String,
        session: ProjectSession,
        store: AppStore,
        targetKind: EntityKind? = nil
    ) async throws -> (added: Int, updated: Int) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EntityRefreshError.emptyInput
        }
        let context = try WorldRequestContext.makeForNarrativeSync(store: store)
        return try await NarrativeSyncGate.shared.withLock(projectID: session.project.id) {
            let snapshot = session.ensureNarrativeState().extractionSnapshot()
            let excerpt = PromptComposer.codePointTail(trimmed, limit: 6_000)

            let extractionPayload = EntityExtractor.buildExtractionPayload(
                manuscriptTail: excerpt,
                existingPages: snapshot.knownEntities,
                existingFactsByEntity: snapshot.factsByEntity,
                targetKind: targetKind
            )
            let raw = try await context.completeStructured(extractionPayload.messages)
            try Task.checkCancellation()

            let latestPages = Array(
                session.ensureNarrativeState()
                    .currentState()
                    .entityPages
                    .values
            )
            let parsed = try EntityExtractor.parseEntities(
                from: raw,
                existingPages: latestPages,
                targetKind: targetKind,
                idMapping: extractionPayload.mapping,
                groundingText: excerpt
            )
            if !parsed.upserts.isEmpty {
                _ = try session.commitNarrativeDelta(
                    PlotNodeDelta(entityPageUpserts: parsed.upserts),
                    summary: "更新档案"
                )
            }
            return (parsed.added, parsed.updated)
        }
    }

    // MARK: - 核查与规则同步辅助

    static func dismissedAuditFindingIDs(for projectID: String) -> Set<String> {
        let key = AppStorageKey.dismissedAuditFindings(projectID)
        let list = UserDefaults.standard.stringArray(forKey: key) ?? []
        return Set(list)
    }

    static func dismissAuditFinding(_ findingID: String, projectID: String) {
        let key = AppStorageKey.dismissedAuditFindings(projectID)
        var set = dismissedAuditFindingIDs(for: projectID)
        guard set.insert(findingID).inserted else { return }
        UserDefaults.standard.set(Array(set).sorted(), forKey: key)
    }

    static func clearDismissedAuditFindings(for projectID: String) {
        UserDefaults.standard.removeObject(forKey: AppStorageKey.dismissedAuditFindings(projectID))
    }

    /// 精确匹配会被 `MemoryAuditor.applyCleanup` 安全修改且不触碰角色认知的条目。
    static func isAutoSafeCleanable(
        _ finding: MemoryFinding,
        in state: NarrativeSnapshot
    ) -> Bool {
        switch finding.action {
        case .compactEntityPage:
            guard let page = state.entityPages[finding.targetID] else { return false }
            let hasDuplicateBoundaries = Set(page.hardBoundaries.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }).count < page.hardBoundaries.count
            return page.summary.count > NarrativeConfig.MemoryAudit.summaryLengthLimit
                || hasDuplicateBoundaries
                || page.hardBoundaries.count > NarrativeConfig.MemoryAudit.hardBoundaryCountLimit
                || page.conflictWarnings.count > NarrativeConfig.MemoryAudit.conflictWarningTrimLimit
        case .promoteThreadReady:
            return state.threads[finding.targetID]?.state == .pending
        case .syncLatestFact, .manualReview:
            return false
        }
    }

    /// 判断 `staleBelief` 是否存在更深剧情节点上的最新事实可供单条同步。
    static func canSyncLatestFact(
        for finding: MemoryFinding,
        workspace: NarrativeState
    ) -> Bool {
        guard finding.action == .syncLatestFact else { return false }
        let state = workspace.currentState()
        guard let belief = state.epistemicBeliefs[finding.targetID] else {
            return false
        }
        let depthByNodeID = workspace.storyGraph.nodeDepthByID()
        return MemoryAuditor.matchingLatestFact(
            for: belief,
            in: state,
            depthByNodeID: depthByNodeID
        ) != nil
    }

    /// 一次性按分类与名称排序返回全部已启用档案，供编辑弹窗在初始化时缓存。
    static func sortedEnabledEntities(from session: ProjectSession) -> [EntityPage] {
        (session.narrativeState?.currentState().entityPages.values.filter(\.enabled) ?? [])
            .sorted { lhs, rhs in
                if lhs.kind.rawValue != rhs.kind.rawValue {
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
                return lhs.name < rhs.name
            }
    }

    static func sortedEnabledEntities(from state: NarrativeSnapshot?) -> [EntityPage] {
        (state?.entityPages.values.filter(\.enabled) ?? [])
            .sorted { lhs, rhs in
                if lhs.kind.rawValue != rhs.kind.rawValue {
                    return lhs.kind.rawValue < rhs.kind.rawValue
                }
                return lhs.name < rhs.name
            }
    }

    /// 将内部英文属性槽位转换为自然可读的中文标签，去除工具感。
    static func humanFactLabel(for attribute: String) -> String {
        FactAttribute.humanLabel(attribute)
    }
}

/// 档案默认圆形徽章：以 44pt 系统亮色实底圆与白色符号区分四类档案。
struct EntityAvatarBadge: View {
    let kind: EntityKind
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 44

    private var tintColor: Color {
        switch kind {
        case .character: return .indigo
        case .location: return .teal
        case .artifact: return .orange
        case .lore: return .purple
        }
    }

    private var symbol: String {
        switch kind {
        case .character: return "person.fill"
        case .location: return "mappin.and.ellipse"
        case .artifact: return "shippingbox.fill"
        case .lore: return "book.closed.fill"
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(tintColor)
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 扁平化多选档案列表区块：复用于关键事件与伏笔编辑弹窗，消除深层嵌套并在标题实时显示已选数量。
struct EntityPickerSection: View {
    let title: String
    let entities: [EntityPage]
    @Binding var selectedIDs: Set<String>

    private var headerTitle: String {
        selectedIDs.isEmpty ? "\(title)（可选）" : "\(title)（已选 \(selectedIDs.count)）"
    }

    var body: some View {
        Section {
            ForEach(entities) { page in
                EntityOptionRow(
                    page: page,
                    isSelected: selectedIDs.contains(page.id),
                    onToggle: { toggle(page.id) }
                )
            }
        } header: {
            AppSectionHeader(title: headerTitle)
        }
    }

    private func toggle(_ entityID: String) {
        if selectedIDs.contains(entityID) {
            selectedIDs.remove(entityID)
        } else {
            selectedIDs.insert(entityID)
        }
    }
}

private struct EntityOptionRow: View {
    let page: EntityPage
    let isSelected: Bool
    let onToggle: () -> Void

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: Theme.Spacing.s) {
                Text(page.name)
                    .font(Theme.labelSmall)
                    .foregroundStyle(.primary)
                StatusPill(text: page.kind.displayName, tone: .neutral)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(Theme.labelSmall)
                        .foregroundStyle(palette.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension Binding where Value == Bool {
    static func isPresent<T>(_ optional: Binding<T?>) -> Binding<Bool> {
        Binding(
            get: { optional.wrappedValue != nil },
            set: { if !$0 { optional.wrappedValue = nil } }
        )
    }
}

private struct ErrorAlertModifier: ViewModifier {
    let title: String
    @Binding var errorMessage: String?

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding.isPresent($errorMessage)) {
            Button("好", role: .cancel) {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

extension View {
    func narrativeErrorAlert(
        _ errorMessage: Binding<String?>,
        title: String = "操作失败"
    ) -> some View {
        modifier(ErrorAlertModifier(title: title, errorMessage: errorMessage))
    }
}
