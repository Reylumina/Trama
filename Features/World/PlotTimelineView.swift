// 剧情线视图：按时间倒序展示线性剧情时间线与伏笔入口。

import Foundation
import SwiftUI
import CoreNarrativeKit

/// 线性时间线布局器：沿父指针展开当前路径并按时间倒序排列。
struct PlotTimelineLayout {

    struct Row: Identifiable {
        let id: String
        let node: PlotNode
        let isHead: Bool
        let isFirst: Bool
        let isLast: Bool
        let parentSummary: String?
    }

    let rows: [Row]
    let totalNodeCount: Int

    static func build(graph: StoryGraph) -> PlotTimelineLayout {
        var spineReversed: [PlotNode] = []
        var cursorID: String? = graph.headNodeID
        var visitedSpine: Set<String> = []
        while let id = cursorID, visitedSpine.insert(id).inserted, let node = graph.nodes[id] {
            spineReversed.append(node)
            cursorID = node.parentID
        }
        let reversedRows = spineReversed
        let rows: [Row] = reversedRows.enumerated().map { index, node in
            Row(
                id: node.id,
                node: node,
                isHead: node.id == graph.headNodeID,
                isFirst: index == 0,
                isLast: index == reversedRows.count - 1,
                parentSummary: node.parentID.flatMap { graph.nodes[$0] }?.summary
            )
        }
        return PlotTimelineLayout(rows: rows, totalNodeCount: graph.nodes.count)
    }
}

struct PlotTimelineView: View {
    @Environment(AppStore.self) private var store
    let session: ProjectSession
    var embeddedInWorld: Bool = false
    var externalBeatTrigger: Int = 0
    var externalThreadTrigger: Int = 0

    private struct SummaryCounts {
        var activeThreadCount = 0
        var readyThreadCount = 0
        var ongoingEventCount = 0
        var resolvedEventCount = 0
        var eventArcCount = 0
    }

    @State private var graph: StoryGraph = StoryGraph.makeInitial()
    @State private var layout: PlotTimelineLayout = PlotTimelineLayout.build(
        graph: StoryGraph.makeInitial()
    )
    @State private var summaryCounts = SummaryCounts()
    @State private var expandedNodeIDs: Set<String> = []
    @State private var showingAddBeatSheet = false
    @State private var addBeatParentID: String?
    @State private var showingPlantThreadSheet = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if embeddedInWorld {
                timelineList
            } else {
                timelineList
                    .navigationTitle("剧情线")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { standaloneToolbar }
            }
        }
        .groupedPageBackground()
        .sensoryFeedback(.selection, trigger: graph.headNodeID) { _, _ in
            store.settings.hapticsEnabled
        }
        .task(id: session.narrative.revision) {
            reloadGraph()
        }
        .onChange(of: externalBeatTrigger) { _, _ in
            addBeatParentID = nil
            showingAddBeatSheet = true
        }
        .onChange(of: externalThreadTrigger) { _, _ in
            showingPlantThreadSheet = true
        }
        .sheet(isPresented: $showingAddBeatSheet) {
            AddPlotBeatSheet(
                session: session,
                parentNodeID: addBeatParentID
            )
        }
        .sheet(isPresented: $showingPlantThreadSheet) {
            PlantThreadSheet(session: session)
        }
        .narrativeErrorAlert($errorMessage, title: "操作失败")
    }

    private var timelineList: some View {
        List {
            threadsSummarySection
            timelineSection
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    @ToolbarContentBuilder
    private var standaloneToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("规划下一幕", systemImage: "plus.rectangle.on.rectangle") {
                    addBeatParentID = nil
                    showingAddBeatSheet = true
                }
                Button("新建伏笔", systemImage: "flag") {
                    showingPlantThreadSheet = true
                }
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("新增剧情或伏笔")
        }
    }

    private var threadsSummarySection: some View {
        Section {
            NavigationLink {
                EpisodicEventsView(session: session)
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Text("关键事件")
                        .font(Theme.label)
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.s)
                    if summaryCounts.eventArcCount > 0 {
                        StatusPill(text: "\(summaryCounts.eventArcCount) 条故事线", tone: .neutral)
                    }
                    Text(
                        summaryCounts.ongoingEventCount == 0 && summaryCounts.resolvedEventCount == 0
                            ? "暂无"
                            : "进行中 \(summaryCounts.ongoingEventCount)，已完结 \(summaryCounts.resolvedEventCount)"
                    )
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
                }
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }

            NavigationLink {
                ProspectiveThreadsView(session: session)
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Text("待回收伏笔")
                        .font(Theme.label)
                        .foregroundStyle(.primary)
                    Spacer(minLength: Theme.Spacing.s)
                    if summaryCounts.readyThreadCount > 0 {
                        StatusPill(text: "\(summaryCounts.readyThreadCount) 待回收", tone: .accent)
                    }
                    Text(summaryCounts.activeThreadCount == 0 ? "暂无" : "\(summaryCounts.activeThreadCount) 条")
                        .font(Theme.numeric)
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
        }
    }

    private var timelineSection: some View {
        Section {
            ForEach(layout.rows) { row in
                StoryActiveNodeRow(
                    row: row,
                    isExpanded: expandedNodeIDs.contains(row.id),
                    descendants: expandedNodeIDs.contains(row.id)
                        ? graph.descendants(of: row.node.id)
                        : [],
                    onToggleExpand: { toggleExpanded(row.id) },
                    onPlanBeatAfter: {
                        addBeatParentID = row.node.id
                        showingAddBeatSheet = true
                    }
                )
                .listRowInsets(EdgeInsets(
                    top: 0,
                    leading: Theme.Spacing.l,
                    bottom: 0,
                    trailing: Theme.Spacing.l
                ))
            }
        } header: {
            AppSectionHeader(
                title: "剧情时间线（\(layout.rows.count) 幕）"
            )
        }
    }

    private func toggleExpanded(_ nodeID: String) {
        if expandedNodeIDs.contains(nodeID) {
            expandedNodeIDs.remove(nodeID)
        } else {
            expandedNodeIDs.insert(nodeID)
        }
    }

    private func reloadGraph() {
        let workspace = session.narrative.ensureState()
        graph = workspace.storyGraph
        layout = PlotTimelineLayout.build(graph: graph)

        let state = workspace.currentState()
        var counts = SummaryCounts()
        for thread in state.threads.values where !thread.state.isTerminal {
            counts.activeThreadCount += 1
            if thread.state == .ready || thread.state == .enacted {
                counts.readyThreadCount += 1
            }
        }
        var arcs = Set<String>()
        for event in state.episodicEvents.values {
            if event.status == .ongoing {
                counts.ongoingEventCount += 1
            } else {
                counts.resolvedEventCount += 1
            }
            let arc = event.arcTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !arc.isEmpty {
                arcs.insert(arc)
            }
        }
        counts.eventArcCount = arcs.count
        summaryCounts = counts
    }
}

/// 规划下一幕弹窗：收拢输入体验，避免常驻占屏。
private struct AddPlotBeatSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let session: ProjectSession
    let parentNodeID: String?

    @State private var summaryDraft = ""
    @State private var errorMessage: String?

    private var trimmedSummary: String {
        summaryDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("规划下一幕内容（如：码头当面拆穿假信）", text: $summaryDraft, axis: .vertical)
                        .font(Theme.label)
                        .lineLimit(2...6)
                } header: {
                    AppSectionHeader(title: "幕次纲要")
                }
            }
            .scrollContentBackground(.hidden)
            .groupedPageBackground()
            .navigationTitle("规划下一幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton(title: "取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    SheetConfirmButton(title: "添加", isEnabled: !trimmedSummary.isEmpty) {
                        saveBeat()
                    }
                }
            }
            .narrativeErrorAlert($errorMessage)
        }
    }

    private func saveBeat() {
        guard !trimmedSummary.isEmpty else { return }
        do {
            try session.narrative.addPlotBeat(
                summary: trimmedSummary,
                parentID: parentNodeID
            )
            store.feedback.toast = "已添加剧情"
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 单轨时间轴节点绘制：展示当前进度与线性承接关系。
private struct StoryActiveTimelineSlot: View {
    let isFirst: Bool
    let isLast: Bool
    let isHead: Bool

    @Environment(\.editorialPalette) private var palette
    @ScaledMetric(relativeTo: .body) private var slotWidth: CGFloat = 18
    @ScaledMetric(relativeTo: .body) private var dotRadius: CGFloat = 4

    var body: some View {
        Color.clear
            .frame(width: slotWidth)
            .background {
                Canvas { context, size in
                    let centerX = size.width * 0.5
                    let midY = size.height * 0.5

                    if !isFirst {
                        var topLine = Path()
                        topLine.move(to: CGPoint(x: centerX, y: 0))
                        topLine.addLine(to: CGPoint(x: centerX, y: midY))
                        context.stroke(topLine, with: .color(Theme.separator), lineWidth: 2)
                    }

                    if !isLast {
                        var bottomLine = Path()
                        bottomLine.move(to: CGPoint(x: centerX, y: midY))
                        bottomLine.addLine(to: CGPoint(x: centerX, y: size.height))
                        context.stroke(bottomLine, with: .color(Theme.separator), lineWidth: 2)
                    }

                    let circleRect = CGRect(
                        x: centerX - dotRadius,
                        y: midY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    let circle = Path(ellipseIn: circleRect)
                    if isHead {
                        context.fill(circle, with: .color(palette.accent))
                        let ringRect = circleRect.insetBy(dx: -3, dy: -3)
                        context.stroke(
                            Path(ellipseIn: ringRect),
                            with: .color(palette.accent),
                            lineWidth: 1.5
                        )
                    } else {
                        context.fill(circle, with: .color(palette.card))
                        context.stroke(circle, with: .color(AppTone.neutral.color), lineWidth: 2)
                    }
                }
            }
    }
}

private struct StoryActiveNodeRow: View {
    let row: PlotTimelineLayout.Row
    let isExpanded: Bool
    let descendants: [PlotNode]
    let onToggleExpand: () -> Void
    let onPlanBeatAfter: () -> Void

    private var node: PlotNode { row.node }

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.m) {
            StoryActiveTimelineSlot(
                isFirst: row.isFirst,
                isLast: row.isLast,
                isHead: row.isHead
            )

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                rowHeader
                summaryButton
                if isExpanded {
                    causalDetails
                }
            }
            .padding(.vertical, Theme.Spacing.s)
        }
    }

    private var rowHeader: some View {
        HStack(spacing: Theme.Spacing.s) {
            if row.isHead {
                StatusPill(text: "当前进度", tone: .accent)
            }
            Spacer(minLength: 0)
            actionMenu
        }
    }

    private var actionMenu: some View {
        Menu {
            Button("在此幕后规划下一幕", action: onPlanBeatAfter)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(Theme.label)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("节点操作")
    }

    private var summaryButton: some View {
        Button(action: onToggleExpand) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(node.summary.isEmpty ? "故事起点" : node.summary)
                    .font(Theme.label)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                if let quote = node.manuscriptAnchor?.quote, !quote.isEmpty {
                    Text("「\(quote)」")
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                        .lineLimit(isExpanded ? nil : 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var causalDetails: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            if let parentSummary = row.parentSummary, !parentSummary.isEmpty {
                Text("承接自：\(parentSummary)")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
            if !descendants.isEmpty {
                let names = descendants.prefix(3).map { $0.summary.isEmpty ? $0.id : $0.summary }
                Text("后续剧情：\(descendants.count) 幕（\(names.joined(separator: " → "))）")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            } else {
                Text("已是当前剧情线末端")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, Theme.Spacing.xs)
    }
}
