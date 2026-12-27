// 世界核查页：排查角色认知冲突、档案冗长、缺少依据的记录与久未回收的伏笔，
// 支持逐条确认（同步事实、保留信息差、跳转编辑或忽略）及安全项一键整理。

import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import SwiftUI

struct MemoryAuditView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.editorialPalette) private var palette
    let session: ProjectSession

    @State private var report: MemoryAuditReport?
    @State private var isAuditing = false
    @State private var isFlushingPending = false
    @State private var isApplyingCleanup = false
    @State private var auditRunID = 0
    @State private var auditTrigger = 0
    @State private var pendingSyncTask: Task<Void, Never>?
    @State private var cleanupTask: Task<Void, Never>?
    @State private var dismissedIDs: Set<String> = []
    @State private var selectedEntityID: String?
    @State private var showingThreads = false
    @State private var errorMessage: String?

    private var pendingSyncCount: Int {
        _ = session.narrative.revision
        return session.narrative.state?.pendingSyncNodeIDs.count ?? 0
    }

    var body: some View {
        let workspace = session.narrative.state
        let state = workspace?.currentState()
        let findings = report?.findings ?? []
        let visible = findings.filter { !dismissedIDs.contains($0.id) }
        let hiddenCount = findings.count - visible.count
        let safeItems = state.map { snapshot in
            visible.filter { WorldAuditTools.isAutoSafeCleanable($0, in: snapshot) }
        } ?? []
        let depthByNodeID = visible.isEmpty ? [:] : (workspace?.storyGraph.nodeDepthByID() ?? [:])

        List {
            actionSection(
                visibleCount: visible.count,
                hiddenDismissedCount: hiddenCount,
                safeItems: safeItems
            )
            findingsSection(
                visible: visible,
                workspace: workspace,
                state: state,
                depthByNodeID: depthByNodeID
            )
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .groupedPageBackground()
        .navigationTitle("世界核查")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(session.narrative.revision)-\(auditTrigger)") {
            dismissedIDs = WorldAuditTools.dismissedAuditFindingIDs(for: session.project.id)
            await runAudit()
        }
        .onDisappear {
            pendingSyncTask?.cancel()
            pendingSyncTask = nil
            cleanupTask?.cancel()
            cleanupTask = nil
        }
        .navigationDestination(item: $selectedEntityID) { id in
            EntityPageDetailView(session: session, entityID: id)
        }
        .navigationDestination(isPresented: $showingThreads) {
            ProspectiveThreadsView(session: session)
        }
        .narrativeErrorAlert($errorMessage, title: "检查失败")
    }

    private func actionSection(
        visibleCount: Int,
        hiddenDismissedCount: Int,
        safeItems: [MemoryFinding]
    ) -> some View {
        Section {
            AsyncActionRow(
                title: "重新核查",
                busyTitle: "正在核查档案与伏笔…",
                isBusy: isAuditing,
                isDisabled: isAuditing || isFlushingPending || isApplyingCleanup
            ) {
                auditTrigger &+= 1
            }

            if pendingSyncCount > 0 {
                AsyncActionRow(
                    title: "补抽待更新正文（\(pendingSyncCount) 幕）",
                    busyTitle: "正在补抽待更新正文…",
                    isBusy: isFlushingPending,
                    isDisabled: isAuditing || isFlushingPending || isApplyingCleanup,
                    action: startPendingSyncFlush
                )
            }

            if report != nil {
                reportSummaryRows(
                    visibleCount: visibleCount,
                    hiddenDismissedCount: hiddenDismissedCount,
                    safeItems: safeItems
                )
            }
        } header: {
            AppSectionHeader(title: "核查与整理")
        }
    }

    @ViewBuilder
    private func reportSummaryRows(
        visibleCount: Int,
        hiddenDismissedCount: Int,
        safeItems: [MemoryFinding]
    ) -> some View {
        Text(
            visibleCount == 0
                ? "未发现待处理的档案冲突或伏笔问题。"
                : "待处理 \(visibleCount) 项，可逐条确认或执行安全整理。"
        )
        .font(Theme.labelSmall)
        .foregroundStyle(.secondary)

        if !safeItems.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Button("一键安全整理（\(safeItems.count) 项）") {
                    applyCleanup(findings: safeItems, toastMessage: nil)
                }
                .disabled(isAuditing || isApplyingCleanup)

                Text("仅自动整理过长档案与推进待触发伏笔，不会修改角色认知。")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
        }

        if hiddenDismissedCount > 0 {
            Button("恢复已忽略项（\(hiddenDismissedCount) 条）") {
                restoreDismissed()
            }
            .font(Theme.labelSmall)
        }
    }

    private func findingsSection(
        visible: [MemoryFinding],
        workspace: NarrativeState?,
        state: NarrativeSnapshot?,
        depthByNodeID: [String: Int]
    ) -> some View {
        Section {
            if report == nil && isAuditing {
                AppStatusLine(kind: .progress, text: "正在扫描设定与伏笔…")
            } else if visible.isEmpty {
                InlineEmptyState(
                    symbol: "checkmark.shield",
                    message: "暂无待处理项。"
                )
            } else {
                ForEach(visible) { finding in
                    findingCard(
                        finding,
                        workspace: workspace,
                        state: state,
                        depthByNodeID: depthByNodeID
                    )
                }
            }
        } header: {
            AppSectionHeader(title: "待处理项（\(visible.count)）")
        }
    }

    private func findingCard(
        _ finding: MemoryFinding,
        workspace: NarrativeState?,
        state: NarrativeSnapshot?,
        depthByNodeID: [String: Int]
    ) -> some View {
        let canSync = finding.action == .syncLatestFact
            && workspace.map {
                WorldAuditTools.canSyncLatestFact(
                    for: finding,
                    workspace: $0,
                    depthByNodeID: depthByNodeID
                )
            } == true
        let canCleanBloat = finding.action == .compactEntityPage
            && state.map { WorldAuditTools.isAutoSafeCleanable(finding, in: $0) } == true
        let canMarkReady = finding.action == .promoteThreadReady
            && state?.threads[finding.targetID]?.state == .pending

        return MemoryFindingCardView(
            finding: finding,
            canSyncLatestFact: canSync,
            canCleanEntityBloat: canCleanBloat,
            canMarkThreadReady: canMarkReady,
            entityDetailID: resolvedEntityID(for: finding, in: state),
            onCleanup: { toast in applyCleanup(findings: [finding], toastMessage: toast) },
            onDismiss: { toast in dismissFinding(finding, toast: toast) },
            onViewEntity: { id in selectedEntityID = id },
            onViewThreads: { showingThreads = true }
        )
    }

    private func resolvedEntityID(for finding: MemoryFinding, in state: NarrativeSnapshot?) -> String? {
        switch finding.kind {
        case .entityPageBloat:
            return finding.targetID
        case .staleBelief, .ungroundedFact:
            if let characterID = state?.epistemicBeliefs[finding.targetID]?.characterID {
                return characterID
            }
            return SlotKey(rawValue: finding.targetID)?.ownerID
        case .overdueThread:
            return nil
        }
    }

    private func runAudit() async {
        auditRunID &+= 1
        let runID = auditRunID
        isAuditing = true
        defer {
            if runID == auditRunID {
                isAuditing = false
            }
        }
        do {
            let nextReport = try await MemoryAuditWorkflow.runOfflineMemoryAuditAsync(
                session: session,
                store: store
            )
            guard !Task.isCancelled, runID == auditRunID else { return }
            report = nextReport
        } catch {
            guard !Task.isCancelled, runID == auditRunID, !error.isLLMCancellation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func startPendingSyncFlush() {
        guard !isFlushingPending else { return }
        pendingSyncTask?.cancel()
        pendingSyncTask = Task { @MainActor in
            await flushPendingSyncs()
            pendingSyncTask = nil
        }
    }

    private func flushPendingSyncs() async {
        guard !isFlushingPending else { return }
        isFlushingPending = true
        defer { isFlushingPending = false }
        do {
            let flushed = try await NarrativeSyncPipeline.flushPendingSyncs(
                session: session,
                store: store
            )
            guard !Task.isCancelled else { return }
            store.feedback.showToast(flushed > 0 ? "已补抽 \(flushed) 幕设定增量" : "暂无可补抽内容")
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func applyCleanup(findings: [MemoryFinding], toastMessage: String?) {
        guard !isApplyingCleanup else { return }
        isApplyingCleanup = true
        cleanupTask?.cancel()
        cleanupTask = Task { @MainActor in
            defer {
                isApplyingCleanup = false
                cleanupTask = nil
            }
            do {
                let cleaned = try await MemoryAuditWorkflow.applyMemoryCleanup(
                    findings: findings,
                    session: session
                )
                guard !Task.isCancelled else { return }
                if let toastMessage {
                    store.feedback.showToast(cleaned > 0 ? toastMessage : "暂无变更")
                } else {
                    store.feedback.showToast(cleaned > 0 ? "已安全整理 \(cleaned) 项" : "没有可自动整理的内容")
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func dismissFinding(_ finding: MemoryFinding, toast: String) {
        WorldAuditTools.dismissAuditFinding(finding.id, projectID: session.project.id)
        dismissedIDs.insert(finding.id)
        store.feedback.showToast(toast)
    }

    private func restoreDismissed() {
        WorldAuditTools.clearDismissedAuditFindings(for: session.project.id)
        dismissedIDs.removeAll()
        store.feedback.toast = "已恢复全部核查项"
    }
}

private struct AsyncActionRow: View {
    let title: String
    let busyTitle: String
    let isBusy: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.s) {
                Text(isBusy ? busyTitle : title)
                if isBusy {
                    Spacer(minLength: 0)
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .disabled(isDisabled)
    }
}

private struct MemoryFindingCardView: View {
    @Environment(\.editorialPalette) private var palette

    let finding: MemoryFinding
    let canSyncLatestFact: Bool
    let canCleanEntityBloat: Bool
    let canMarkThreadReady: Bool
    let entityDetailID: String?
    let onCleanup: (String) -> Void
    let onDismiss: (String) -> Void
    let onViewEntity: (String) -> Void
    let onViewThreads: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(spacing: Theme.Spacing.s) {
                StatusPill(
                    text: severityLabel(finding.severity),
                    tone: severityTone(finding.severity)
                )
                StatusPill(text: kindLabel(finding.kind), tone: .neutral)
                Spacer(minLength: 0)
            }

            Text(finding.title)
                .font(Theme.labelEmphasis)
                .foregroundStyle(.primary)

            Text(finding.detail)
                .font(Theme.labelSmall)
                .foregroundStyle(.secondary)

            if let quote = finding.anchor?.quote, !quote.isEmpty {
                Text("依据：「\(quote)」")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }

            actionButtons
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private var actionButtons: some View {
        HStack(spacing: Theme.Spacing.m) {
            switch finding.kind {
            case .staleBelief:
                staleBeliefActions
            case .entityPageBloat:
                entityBloatActions
            case .overdueThread:
                overdueThreadActions
            case .ungroundedFact:
                ungroundedFactActions
            }
        }
        .font(Theme.labelSmall)
        .buttonStyle(.borderless)
        .padding(.top, Theme.Spacing.xs)
    }

    @ViewBuilder
    private var staleBeliefActions: some View {
        if canSyncLatestFact {
            Button("同步事实") { onCleanup("已同步角色认知") }
                .tint(palette.accent)
            Button("保留信息差") { onDismiss("已保留角色信息差") }
        } else {
            Button("确认现状") { onDismiss("已忽略此提示") }
        }
        if let entityDetailID {
            Spacer(minLength: 0)
            Button("查看档案") { onViewEntity(entityDetailID) }
        }
    }

    @ViewBuilder
    private var entityBloatActions: some View {
        if canCleanEntityBloat {
            Button("精简档案") { onCleanup("已精简档案") }
                .tint(palette.accent)
        }
        Button("忽略") { onDismiss("已忽略此提示") }
        Spacer(minLength: 0)
        Button("查看档案") { onViewEntity(finding.targetID) }
    }

    @ViewBuilder
    private var overdueThreadActions: some View {
        if canMarkThreadReady {
            Button("标为可回收") { onCleanup("已标为可回收") }
                .tint(palette.accent)
        }
        Button("忽略") { onDismiss("已忽略此提示") }
        Spacer(minLength: 0)
        Button("查看伏笔") { onViewThreads() }
    }

    @ViewBuilder
    private var ungroundedFactActions: some View {
        Button("确认保留") { onDismiss("已保留该记录") }
        if let entityDetailID {
            Spacer(minLength: 0)
            Button("查看档案") { onViewEntity(entityDetailID) }
        }
    }

    private func severityLabel(_ severity: MemoryIssueSeverity) -> String {
        switch severity {
        case .high: return "高"
        case .medium: return "中"
        case .low: return "低"
        }
    }

    private func severityTone(_ severity: MemoryIssueSeverity) -> AppTone {
        switch severity {
        case .high: return .danger
        case .medium: return .warning
        case .low: return .neutral
        }
    }

    private func kindLabel(_ kind: MemoryIssueKind) -> String {
        switch kind {
        case .staleBelief: return "认知冲突"
        case .entityPageBloat: return "档案过长"
        case .overdueThread: return "久未回收"
        case .ungroundedFact: return "缺少依据"
        }
    }
}
