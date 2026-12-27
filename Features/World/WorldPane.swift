// 「世界」工作台：档案、剧情与文风三栏直出界面，以及顶栏动作和世界核查入口。

import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import SwiftUI

enum WorldTab: String, CaseIterable, Identifiable, Hashable {
    case entities = "档案"
    case plot = "剧情"
    case style = "文风"

    var id: String { rawValue }
}

enum WorldBusy: Equatable {
    case distillingStyle
    case syncingManuscript(progressText: String?)

    var label: String {
        switch self {
        case .distillingStyle: return "正在提炼文风…"
        case .syncingManuscript(let progressText):
            return progressText ?? "正在同步正文到档案与剧情…"
        }
    }
}

/// 后台任务登记令牌的持有盒。
///
/// 用于在任务注册与生命周期结束间传递令牌，避免闭包捕获局部可变状态。
private final class WorldTaskToken {
    var value: UUID?
}

struct WorldPane: View {
    @Environment(AppStore.self) private var store
    let session: ProjectSession

    @State private var tab: WorldTab = .entities
    @State private var entityKindFilter: EntityKind? = nil
    @State private var entityCreateTrigger = 0
    @State private var plotBeatTrigger = 0
    @State private var plotThreadTrigger = 0

    @State private var showingAudit = false
    @State private var showingStyleLint = false
    @State private var pendingAuditCount = 0
    @State private var auditRefreshTrigger = 0

    private struct RawResponsePayload: Identifiable {
        let id = UUID()
        let text: String
    }

    private struct AuditRefreshKey: Equatable {
        let projectID: String
        let narrativeRevision: Int
        let auditRefreshTrigger: Int
    }

    @State private var busy: WorldBusy? = nil
    @State private var statusMessage: String? = nil
    @State private var lastRawResponse: String? = nil
    @State private var presentedRawResponse: RawResponsePayload? = nil
    @State private var worldTask: Task<Void, Never>?

    @ScaledMetric(relativeTo: .footnote) private var statusSlotHeight: CGFloat = 36
    @ScaledMetric(relativeTo: .footnote) private var statusIconWidth: CGFloat = 16

    private let allEntityKinds: [EntityKind] = EntityKind.allCases

    init(session: ProjectSession) {
        self.session = session
        #if DEBUG
        if let launch = WorldPane.launchTab {
            _tab = State(initialValue: launch)
        }
        #endif
    }

    #if DEBUG
    private static var launchTab: WorldTab? {
        switch LaunchArguments.worldTab {
        case "entities": return .entities
        case "plot": return .plot
        case "style", "rules":
            return .style
        default:
            return nil
        }
    }
    #endif

    private var hasManuscriptContent: Bool {
        session.manuscriptCharacterCount > 0 || session.bodyPageCount > 0
    }

    private var isSyncingManuscript: Bool {
        if case .syncingManuscript = busy { return true }
        return false
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("世界分栏", selection: $tab) {
                ForEach(WorldTab.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.vertical, Theme.Spacing.s)

            statusArea

            switch tab {
            case .entities:
                EntityPagesView(
                    session: session,
                    embeddedInWorld: true,
                    externalSelectedKind: $entityKindFilter,
                    externalCreateTrigger: entityCreateTrigger,
                    isExtractingExternal: isSyncingManuscript,
                    onExtractEntities: {
                        startManuscriptSync(rescanFromStart: false)
                    }
                )
            case .plot:
                PlotTimelineView(
                    session: session,
                    embeddedInWorld: true,
                    externalBeatTrigger: plotBeatTrigger,
                    externalThreadTrigger: plotThreadTrigger
                )
            case .style:
                WorldStyleView(
                    session: session,
                    isDistillingStyle: busy == .distillingStyle,
                    isActionDisabled: busy != nil,
                    onDistillStyle: { refreshTemplate in
                        startStyleDistillation(refreshTemplate: refreshTemplate)
                    }
                )
            }
        }
        .themeAnimation(Theme.motionSelection, value: tab)
        .groupedPageBackground()
        .sensoryFeedback(.selection, trigger: tab) { _, _ in store.settings.hapticsEnabled }
        .toolbar { worldToolbar }
        .navigationDestination(isPresented: $showingAudit) {
            MemoryAuditView(session: session)
        }
        .navigationDestination(isPresented: $showingStyleLint) {
            StyleLintCardView(session: session)
        }
        .onChange(of: showingAudit) { _, presented in
            if !presented {
                auditRefreshTrigger &+= 1
            }
        }
        .task(id: auditRefreshKey) {
            await refreshAuditBadge()
        }
        .onDisappear {
            session.scheduleSave()
        }
        .sheet(item: $presentedRawResponse) { payload in
            WorldRawResponseSheet(text: payload.text)
        }
    }

    // MARK: - 导航栏动作

    private var auditRefreshKey: AuditRefreshKey {
        AuditRefreshKey(
            projectID: session.project.id,
            narrativeRevision: session.narrative.revision,
            auditRefreshTrigger: auditRefreshTrigger
        )
    }

    @ToolbarContentBuilder
    private var worldToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            switch tab {
            case .entities:
                entityFilterMenu
                entityAddMenu
            case .plot:
                plotAddMenu
            case .style:
                rulesMoreMenu
            }

            auditToolbarButton
        }
    }

    private var entityFilterMenu: some View {
        Menu {
            Picker("按分类筛选", selection: $entityKindFilter) {
                Text("全部").tag(EntityKind?.none)
                ForEach(allEntityKinds, id: \.rawValue) { kind in
                    Text(WorldAuditTools.entityKindLabel(kind))
                        .tag(EntityKind?.some(kind))
                }
            }
        } label: {
            Image(
                systemName: entityKindFilter == nil
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .accessibilityLabel("按分类筛选")
    }

    private var entityAddMenu: some View {
        Menu {
            Button("新建档案", systemImage: "plus") {
                entityCreateTrigger &+= 1
            }
            Divider()
            Button("同步未提取正文", systemImage: "arrow.triangle.2.circlepath") {
                startManuscriptSync(rescanFromStart: false)
            }
            .disabled(busy != nil || !hasManuscriptContent)
            Button("重扫全书正文", systemImage: "arrow.counterclockwise") {
                startManuscriptSync(rescanFromStart: true)
            }
            .disabled(busy != nil || !hasManuscriptContent)
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("添加或同步档案")
    }

    private var plotAddMenu: some View {
        Menu {
            Button("规划下一幕", systemImage: "plus.rectangle.on.rectangle") {
                plotBeatTrigger &+= 1
            }
            Button("新建伏笔", systemImage: "flag") {
                plotThreadTrigger &+= 1
            }
            Divider()
            Button("同步未提取正文", systemImage: "arrow.triangle.2.circlepath") {
                startManuscriptSync(rescanFromStart: false)
            }
            .disabled(busy != nil || !hasManuscriptContent)
            Button("重扫全书正文", systemImage: "arrow.counterclockwise") {
                startManuscriptSync(rescanFromStart: true)
            }
            .disabled(busy != nil || !hasManuscriptContent)
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel("新增剧情或伏笔")
    }

    private var rulesMoreMenu: some View {
        Menu {
            Button("提炼文风", systemImage: "wand.and.stars") {
                let hasTemplate = !session.narrative.styleTemplate
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                startStyleDistillation(refreshTemplate: hasTemplate)
            }
            .disabled(busy != nil || !hasManuscriptContent)

            Divider()

            Button("行文观感", systemImage: "wand.and.stars") {
                showingStyleLint = true
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多文风操作")
    }

    private var auditToolbarButton: some View {
        Button {
            showingAudit = true
        } label: {
            if pendingAuditCount > 0 {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(AppTone.warning.color)
            } else {
                Image(systemName: "checkmark.shield")
            }
        }
        .accessibilityLabel(pendingAuditCount > 0 ? "世界核查，\(pendingAuditCount) 项待处理" : "世界核查")
    }

    // MARK: - 状态条

    @ViewBuilder
    private var statusArea: some View {
        if busy != nil || statusMessage != nil || lastRawResponse != nil {
            HStack(spacing: Theme.Spacing.s) {
                statusIcon
                    .frame(width: statusIconWidth)
                statusContent
            }
            .frame(minHeight: statusSlotHeight)
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.bottom, Theme.Spacing.xs)
        }
    }

    @ViewBuilder
    private var statusContent: some View {
        if busy == nil, statusMessage == nil, lastRawResponse != nil {
            rawResponseButton
        } else {
            Text(statusText)
                .font(Font.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: Theme.Spacing.s)
            statusTrailingAction
        }
    }

    private var rawResponseButton: some View {
        Button {
            guard let raw = lastRawResponse, !raw.isEmpty else { return }
            presentedRawResponse = RawResponsePayload(text: raw)
        } label: {
            HStack(spacing: Theme.Spacing.s) {
                Text("查看上次原始响应")
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
            }
            .font(Font.footnote)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusTrailingAction: some View {
        if busy != nil, worldTask != nil {
            Button("停止") {
                worldTask?.cancel()
            }
            .font(Font.footnote.weight(.semibold))
            .buttonStyle(.borderless)
            .frame(minHeight: Theme.Layout.hitTarget)
            .contentShape(Rectangle())
        } else if statusMessage != nil {
            Button {
                self.statusMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(Font.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: Theme.Layout.hitTarget, height: Theme.Layout.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("关闭提示")
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if busy != nil {
            ProgressView().controlSize(.mini)
        } else if statusMessage != nil {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(AppTone.success.color)
        } else {
            Image(systemName: "doc.text.magnifyingglass")
                .foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        if let statusMessage, !statusMessage.isEmpty { return statusMessage }
        if let busy { return busy.label }
        return ""
    }

    // MARK: - 后台任务

    private func refreshAuditBadge() async {
        do {
            try await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let report = try await MemoryAuditWorkflow.runOfflineMemoryAuditAsync(
                session: session,
                store: store
            )
            guard !Task.isCancelled else { return }
            let dismissed = WorldAuditTools.dismissedAuditFindingIDs(for: session.project.id)
            pendingAuditCount = report.findings.filter { !dismissed.contains($0.id) }.count
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            pendingAuditCount = 0
        }
    }

    private func startTrackedTask(_ work: @escaping @MainActor () async -> Void) {
        let token = WorldTaskToken()
        let task = Task { @MainActor in
            await work()
            self.worldTask = nil
            if let value = token.value {
                self.store.sessionRegistry.finishWorldTask(
                    for: self.session.project.id,
                    token: value
                )
            }
        }
        worldTask = task
        token.value = store.sessionRegistry.registerWorldTask(task, for: session.project.id)
    }

    private func startWorldTask(
        kind: WorldBusy,
        cancelled: String,
        operation: @escaping @MainActor () async throws -> String
    ) {
        guard busy == nil else {
            statusMessage = "当前任务还没结束，请稍候。"
            return
        }
        busy = kind
        statusMessage = nil
        startTrackedTask {
            do {
                self.statusMessage = try await operation()
            } catch {
                if error.isLLMCancellation {
                    self.statusMessage = cancelled
                } else {
                    self.handle(error)
                }
            }
            self.busy = nil
        }
    }

    private func startStyleDistillation(refreshTemplate: Bool) {
        startWorldTask(
            kind: .distillingStyle,
            cancelled: "已停止提炼文风。"
        ) {
            try await StyleDistillWorkflow.distillStyleProfile(
                session: self.session,
                store: self.store,
                refreshTemplate: refreshTemplate
            )
        }
    }

    private func startManuscriptSync(rescanFromStart: Bool) {
        let initialText = rescanFromStart ? "正在从头重扫全书正文…" : "正在同步未提取正文…"
        startWorldTask(
            kind: .syncingManuscript(progressText: initialText),
            cancelled: "已暂停同步，下次可从断点继续。"
        ) {
            let result = try await NarrativeSyncPipeline.syncManuscript(
                session: self.session,
                store: self.store,
                rescanFromStart: rescanFromStart,
                onProgress: { progress in
                    let current = min(
                        progress.totalChunks,
                        progress.stageLabel.isEmpty ? progress.completedChunks : progress.completedChunks + 1
                    )
                    let stageSuffix = progress.stageLabel.isEmpty ? "" : " · \(progress.stageLabel)"
                    self.busy = .syncingManuscript(
                        progressText: "正在同步正文（\(current)/\(progress.totalChunks) 段\(stageSuffix)）…"
                    )
                }
            )
            if result.processedChunks == 0 {
                return "正文已全部同步，无需重复提取。"
            }
            return "已同步 \(result.processedChunks) 段正文（新增档案 \(result.entitiesAdded)，事件 \(result.eventsUpdated)，伏笔 \(result.threadsUpdated)）。"
        }
    }

    // MARK: - 错误

    @MainActor
    private func handle(_ error: Error) {
        if let runError = error as? WorldRunError {
            var message = runError.message
            if let raw = runError.rawResponse, !raw.isEmpty {
                lastRawResponse = raw
                let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = trimmedRaw.count > 240 ? String(trimmedRaw.prefix(240)) + "…" : trimmedRaw
                message += "\n\n原始响应片段：\n" + snippet
            }
            store.feedback.errorMessage = message
        } else {
            store.feedback.errorMessage = error.localizedDescription
        }
    }
}

/// 世界面板出错时展示模型原始响应的弹窗。
struct WorldRawResponseSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "（没有保存下来的原始响应）" : text)
                    .font(Theme.numeric)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.l)
            }
            .pageBackground()
            .navigationTitle("原始响应")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
