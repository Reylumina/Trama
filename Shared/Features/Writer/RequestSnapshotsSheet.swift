// 提示词回看：倒序列出 `session.conversation.requestSnapshots`，详情保留原始消息顺序与预算。

import CoreModelKit
import SwiftUI
import CoreLLMKit

struct RequestSnapshotsSheet: View {
    @Bindable var session: ProjectSession

    @Environment(\.dismiss) private var dismiss
    @State private var selected: RequestSnapshot?
    @State private var confirmingClear = false
    @State private var pendingDelete: RequestSnapshot?

    private var ordered: [RequestSnapshot] {
        session.conversation.requestSnapshots.sorted { $0.createdAt > $1.createdAt }
    }

    private var cacheStats: LLMTokenUsage.CacheStats {
        LLMTokenUsage.currentCacheStats()
    }

    var body: some View {
        NavigationStack {
            content
                .groupedPageBackground()
                .navigationTitle("提示词回看")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
                .deleteConfirmationDialog("清空回看记录？", isPresented: $confirmingClear, actionTitle: "清空") {
                    session.conversation.clearRequestSnapshots()
                }
                .deleteConfirmationDialog({ _ in "删除此回看记录？" }, item: $pendingDelete) { snapshot in
                    session.conversation.deleteRequestSnapshots([snapshot.id])
                }
                .sheet(item: $selected) { snapshot in
                    RequestSnapshotDetail(snapshot: snapshot)
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if ordered.isEmpty {
            EmptyStateView(symbol: "text.magnifyingglass", title: "还没有请求记录")
        } else {
            list
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if !ordered.isEmpty {
                Button("清空") { confirmingClear = true }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("完成") { dismiss() }
        }
    }

    private var list: some View {
        List {
            if cacheStats.requestsWithUsage > 0 {
                Section {
                    CacheStatsSummaryRow(stats: cacheStats)
                } header: {
                    AppSectionHeader(title: "前缀缓存命中统计")
                }
            }

            Section {
                ForEach(ordered) { snapshot in
                    RequestSnapshotRow(
                        snapshot: snapshot,
                        onSelect: { selected = snapshot },
                        onDelete: { pendingDelete = snapshot }
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }
}

private struct RequestSnapshotRow: View {
    let snapshot: RequestSnapshot
    let onSelect: () -> Void
    let onDelete: () -> Void

    private static let timestampStyle = Date.VerbatimFormatStyle(
        format: "\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
        locale: Locale(identifier: "zh_CN"),
        timeZone: .current,
        calendar: Calendar(identifier: .gregorian)
    )

    private var tokenLine: String {
        "估算 \(snapshot.estimatedInputTokens) tok，预算 \(snapshot.inputBudgetTokens)，窗口 \(snapshot.modelContextWindowTokens)"
    }

    /// 解析 `sourceIds` 生成来源描述标签，无记录或未知前缀时返回 nil。
    private var sourceLabel: String? {
        guard let first = snapshot.sourceIds.first else { return nil }
        let prefix = first.split(separator: ":", maxSplits: 1).first.map(String.init) ?? first
        let name: String? = switch prefix {
        case "body": "正文"
        case "preset": "预设"
        case "skill": "技能"
        case "corpus": "语料"
        case "worldbook": "世界书"
        case "narrative": "世界与剧情"
        case "assistant": "补充指令"
        case "rules": "去 AI 味规则"
        case "recall": "完整正文召回"
        case "history": "历史对话"
        default: nil
        }
        return name.map { "来源：\($0)" }
    }

    var body: some View {
        Button(action: onSelect) {
            rowContent
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDelete) {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.createdAt.formatted(Self.timestampStyle))
                    .font(Font.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: Theme.Spacing.s)
                Text("\(snapshot.messages.count) 条消息")
                    .font(Font.caption)
                    .foregroundStyle(.tertiary)
            }

            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                if let sourceLabel {
                    StatusPill(text: sourceLabel)
                }
                Text(tokenLine)
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if snapshot.omittedHistoryMessages > 0 {
                Text("丢弃 \(snapshot.omittedHistoryMessages) 条历史消息")
                    .font(Font.caption)
                    .foregroundStyle(AppTone.warning.color)
            }
            if !snapshot.sourceIds.isEmpty {
                Text(snapshot.sourceIds.joined(separator: "、"))
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.Spacing.xs)
        .contentShape(Rectangle())
    }
}

private struct CacheStatsSummaryRow: View {
    let stats: LLMTokenUsage.CacheStats

    private var hitPct: Int {
        Int((stats.hitRate * 100).rounded())
    }

    private var hitTone: AppTone {
        if hitPct >= 50 {
            .success
        } else if hitPct > 0 {
            .accent
        } else {
            .neutral
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.s) {
                StatusPill(text: "累计命中率 \(hitPct)%", tone: hitTone)
                Text("共 \(stats.requestsWithUsage) 次含 usage 请求")
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
            }
            Text("累计命中 \(stats.totalCachedPromptTokens) / \(stats.totalPromptTokens) prompt tok")
                .font(Theme.numericSmall)
                .foregroundStyle(.secondary)
            if !stats.lastProvider.isEmpty {
                Text("最近（\(stats.lastProvider)）：命中 \(stats.lastCachedTokens) / \(stats.lastPromptTokens) tok")
                    .font(Theme.metadata)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}

private struct RequestSnapshotDetail: View {
    let snapshot: RequestSnapshot

    @Environment(\.dismiss) private var dismiss
    /// 默认仅渲染前 400 字符预览，展开后加载全文，防止超长上下文渲染阻塞主线程。
    @State private var expandedIndices: Set<Int> = []

    var body: some View {
        NavigationStack {
            detailScroll
                .pageBackground()
                .navigationTitle("请求详情")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { doneToolbar }
        }
    }

    @ToolbarContentBuilder
    private var doneToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("完成") { dismiss() }
        }
    }

    private var detailScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.m) {
                summary
                Divider().overlay(Theme.separator)

                ForEach(Array(snapshot.messages.enumerated()), id: \.offset) { index, message in
                    messageCard(index: index, message: message)
                }
            }
            .padding(Theme.Spacing.l)
        }
    }

    private func messageCard(index: Int, message: LLMMessage) -> some View {
        VStack(spacing: Theme.Spacing.m) {
            SnapshotMessageCard(
                index: index,
                message: message,
                isExpanded: expandedIndices.contains(index),
                onToggleExpand: { toggleExpand(index) }
            )
            Divider().overlay(Theme.separator)
        }
    }

    private func toggleExpand(_ index: Int) {
        if expandedIndices.contains(index) {
            expandedIndices.remove(index)
        } else {
            expandedIndices.insert(index)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            AppValueRow(
                title: "模型",
                value: snapshot.modelId.isEmpty ? "（未记录）" : snapshot.modelId
            )
            AppValueRow(title: "估算输入", value: "\(snapshot.estimatedInputTokens) tok")
            AppValueRow(title: "输入预算", value: "\(snapshot.inputBudgetTokens) tok")
            AppValueRow(title: "上下文窗口", value: "\(snapshot.modelContextWindowTokens) tok")
            AppValueRow(title: "输出预留", value: "\(snapshot.outputReserveTokens) tok")
            AppValueRow(title: "丢弃历史", value: "\(snapshot.omittedHistoryMessages) 条")
        }
        .padding(.bottom, Theme.Spacing.s)
    }
}

private struct SnapshotMessageCard: View {
    let index: Int
    let message: LLMMessage
    let isExpanded: Bool
    let onToggleExpand: () -> Void

    private static let previewCharacters = 400

    private var displayedText: String {
        isExpanded
            ? message.content
            : String(message.content.prefix(Self.previewCharacters))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack {
                Text("#\(index + 1) \(message.role)")
                    .font(Theme.numeric)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                Text("\(message.content.count) 字")
                    .font(Theme.numericSmall)
                    .foregroundStyle(.tertiary)
            }

            Text(displayedText)
                .font(Theme.numeric)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            if message.content.count > Self.previewCharacters {
                Button(isExpanded ? "收起" : "展开全文", action: onToggleExpand)
                    .font(Font.caption)
            }
        }
    }
}
