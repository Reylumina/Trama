// 提示词回看：按原始发送顺序展示 `ProjectPayload.requestSnapshots` 中的 messages 与预算。

import SwiftUI

struct RequestSnapshotsSheet: View {
    @Bindable var session: ProjectSession

    @Environment(\.dismiss) private var dismiss
    @State private var selected: RequestSnapshot?
    @State private var confirmingClear = false
    @State private var pendingDelete: RequestSnapshot?

    private var ordered: [RequestSnapshot] {
        session.payload.requestSnapshots.sorted { $0.createdAt > $1.createdAt }
    }

    private var cacheStats: LLMTokenUsage.CacheStats {
        LLMTokenUsage.currentCacheStats()
    }

    var body: some View {
        NavigationStack {
            Group {
                if ordered.isEmpty {
                    EmptyStateView(
                        symbol: "text.magnifyingglass",
                        title: "还没有请求记录"
                    )
                } else {
                    list
                }
            }
            .groupedPageBackground()
            .navigationTitle("提示词回看")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !ordered.isEmpty {
                        Button("清空") { confirmingClear = true }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .deleteConfirmationDialog("清空回看记录？", isPresented: $confirmingClear, actionTitle: "清空") {
                session.clearRequestSnapshots()
            }
            .deleteConfirmationDialog({ _ in "删除此回看记录？" }, item: $pendingDelete) { snapshot in
                session.deleteRequestSnapshots([snapshot.id])
            }
            .sheet(item: $selected) { snapshot in
                RequestSnapshotDetail(snapshot: snapshot)
            }
        }
    }

    private func snapshotRow(_ snapshot: RequestSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(formatted(snapshot.createdAt))
                    .font(Font.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: Theme.Spacing.s)
                Text("\(snapshot.messages.count) 条消息")
                    .font(Font.caption)
                    .foregroundStyle(.tertiary)
            }

            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                if let label = sourceLabel(for: snapshot) {
                    StatusPill(text: label)
                }
                Text(tokenLine(snapshot))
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

    private var list: some View {
        List {
            if cacheStats.requestsWithUsage > 0 {
                Section {
                    cacheStatsRow
                } header: {
                    AppSectionHeader(title: "前缀缓存命中统计")
                }
            }

            Section {
                ForEach(ordered) { snapshot in
                    Button {
                        selected = snapshot
                    } label: {
                        snapshotRow(snapshot)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDelete = snapshot
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private var cacheStatsRow: some View {
        let hitPct = Int((cacheStats.hitRate * 100).rounded())
        return VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.s) {
                StatusPill(
                    text: "累计命中率 \(hitPct)%",
                    tone: hitPct >= 50 ? .success : (hitPct > 0 ? .accent : .neutral)
                )
                Text("共 \(cacheStats.requestsWithUsage) 次含 usage 请求")
                    .font(Theme.numericSmall)
                    .foregroundStyle(.secondary)
            }
            Text("累计命中 \(cacheStats.totalCachedPromptTokens) / \(cacheStats.totalPromptTokens) prompt tok")
                .font(Theme.numericSmall)
                .foregroundStyle(.secondary)
            if !cacheStats.lastProvider.isEmpty {
                Text("最近（\(cacheStats.lastProvider)）：命中 \(cacheStats.lastCachedTokens) / \(cacheStats.lastPromptTokens) tok")
                    .font(Theme.metadata)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private func formatted(_ date: Date) -> String {
        Self.formatter.string(from: date)
    }

    private func tokenLine(_ snapshot: RequestSnapshot) -> String {
        "估算 \(snapshot.estimatedInputTokens) tok，预算 \(snapshot.inputBudgetTokens)，窗口 \(snapshot.modelContextWindowTokens)"
    }

    /// 解析 `sourceIds` 生成来源描述标签，无记录时返回 nil。
    private func sourceLabel(for snapshot: RequestSnapshot) -> String? {
        guard let first = snapshot.sourceIds.first else { return nil }
        let prefix = first.split(separator: ":", maxSplits: 1).first.map(String.init) ?? first
        let name: String
        switch prefix {
        case "body": name = "正文"
        case "preset": name = "预设"
        case "skill": name = "技能"
        case "assistant": name = "补充指令"
        case "rules": name = "去 AI 味规则"
        case "recall": name = "完整正文召回"
        case "history": name = "历史对话"
        default: return nil
        }
        return "来源：\(name)"
    }

    /// 静态缓存 DateFormatter 实例，避免重复创建产生开销。
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}

private struct RequestSnapshotDetail: View {
    let snapshot: RequestSnapshot

    @Environment(\.dismiss) private var dismiss
    /// 默认仅渲染前 400 字符预览，展开后显示全文，防止超长上下文渲染阻塞主线程。
    @State private var expandedIndices: Set<Int> = []

    private static let previewCharacters = 400

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.m) {
                    summary
                    Divider().overlay(Theme.separator)

                    ForEach(Array(snapshot.messages.enumerated()), id: \.offset) { index, message in
                        messageRow(index: index, message: message)
                        Divider().overlay(Theme.separator)
                    }
                }
                .padding(Theme.Spacing.l)
            }
            .pageBackground()
            .navigationTitle("请求详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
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

    @ViewBuilder
    private func messageRow(index: Int, message: LLMMessage) -> some View {
        let expanded = expandedIndices.contains(index)
        let preview = String(message.content.prefix(Self.previewCharacters))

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

            if expanded {
                Text(message.content)
                    .font(Theme.numeric)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(preview)
                    .font(Theme.numeric)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if message.content.count > Self.previewCharacters {
                Button(expanded ? "收起" : "展开全文") {
                    if expanded {
                        expandedIndices.remove(index)
                    } else {
                        expandedIndices.insert(index)
                    }
                }
                .font(Font.caption)
            }
        }
    }
}
