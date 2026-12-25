import Charts
import Foundation
import SwiftUI

/// 软件占用：`Application Support/Trama` 的目录大小与项目数。
///
/// 仅读取文件元数据（不解析正文内容），可在页面呈现时高效计算。
struct SettingsStorageSection: View {
    let store: AppStore

    @State private var bytes: Int64 = 0
    @State private var measured = false

    var body: some View {
        Section {
            AppValueRow(
                title: "目录占用",
                value: measured ? settingsByteText(bytes) : "计算中…"
            )
            AppValueRow(
                title: "书项目",
                value: "\(store.projects.count) 本（回收站 \(store.trashedProjects.count)）"
            )

            Button {
                measure()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "arrow.clockwise")
                    Text("重新计算")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
            .disabled(!measured && bytes == 0)
        } header: {
            AppSectionHeader(title: "软件占用")
        }
        .task { measure() }
    }

    @MainActor
    private func measure() {
        measured = false
        let root = store.fileStore.root
        Task { @MainActor in
            let total = await Task.detached(priority: .utility) {
                SettingsStorageSection.directoryBytes(root)
            }.value
            bytes = total
            measured = true
        }
    }

    static func directoryBytes(_ root: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileSizeKey,
        ]
        guard
            let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: nil
            )
        else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}

/// 全局 Token 消耗看板：KPI 总览、近 7/14 日可点选堆叠趋势图、带中心指标的构成环形图、紧凑模型消耗排行与正文估算。
struct TokenUsageSection: View {
    let store: AppStore

    @State private var rangeDays = 7
    @State private var selectedDayLabel: String?
    @State private var contentTokens = 0
    @State private var measured = false

    private var ledger: TokenUsageLedger { store.tokenUsageLedger }

    private var effectiveTotal: Int {
        max(store.settings.tokenUsageTotal, ledger.totalTokens)
    }

    var body: some View {
        overviewSection
        trendChartSection
        breakdownSection
        modelRankingSection
        manuscriptSection
    }

    // MARK: - 1. 总览 KPI

    private var overviewSection: some View {
        Section {
            VStack(spacing: Theme.Spacing.m) {
                HStack(alignment: .top, spacing: Theme.Spacing.m) {
                    TokenMetricTile(
                        title: "累计总消耗",
                        value: compactTokenText(effectiveTotal),
                        footnote: "\(effectiveTotal.formatted()) tokens"
                    )
                    Divider()
                    TokenMetricTile(
                        title: "近 7 日消耗",
                        value: compactTokenText(ledger.lastNDaysTotal(7)),
                        footnote: "\(ledger.totalRequests) 次请求"
                    )
                }
                Divider()
                HStack(alignment: .top, spacing: Theme.Spacing.m) {
                    TokenMetricTile(
                        title: "缓存命中率",
                        value: percentText(ledger.cacheHitRate),
                        footnote: "已省 \(compactTokenText(ledger.totalCachedTokens))",
                        indicatorColor: Theme.Chart.cached
                    )
                    Divider()
                    TokenMetricTile(
                        title: "输入 / 输出比",
                        value: ioRatioText,
                        footnote: "输出 \(compactTokenText(ledger.totalCompletionTokens))",
                        indicatorColor: Theme.Chart.completion
                    )
                }
            }
            .padding(.vertical, Theme.Spacing.xs)
        } header: {
            AppSectionHeader(title: "用量总览")
        }
    }

    // MARK: - 2. 每日堆叠趋势柱状图

    private var trendChartSection: some View {
        let buckets = ledger.recentDays(rangeDays)
        let hasDailyData = buckets.contains { $0.totalTokens > 0 }
        let selectedBucket = selectedDayLabel.flatMap { label in
            buckets.first { TokenUsageDayBucket.shortLabel($0.dayKey) == label }
        }
        return Section {
            Picker("统计周期", selection: $rangeDays) {
                Text("近 7 天").tag(7)
                Text("近 14 天").tag(14)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            .onChange(of: rangeDays) { _, _ in
                selectedDayLabel = nil
            }

            if hasDailyData {
                if let bucket = selectedBucket {
                    HStack(spacing: Theme.Spacing.m) {
                        Text(TokenUsageDayBucket.shortLabel(bucket.dayKey))
                            .font(Theme.labelSmall.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("常规 \(compactTokenText(bucket.uncachedPromptTokens))")
                            .font(Theme.numericSmall)
                            .foregroundStyle(.secondary)
                        Text("缓存 \(compactTokenText(bucket.cachedTokens))")
                            .font(Theme.numericSmall)
                            .foregroundStyle(.secondary)
                        Text("输出 \(compactTokenText(bucket.completionTokens))")
                            .font(Theme.numericSmall)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .listRowSeparator(.hidden)
                }

                Chart {
                    ForEach(buckets) { bucket in
                        let label = TokenUsageDayBucket.shortLabel(bucket.dayKey)
                        let dimmed = selectedDayLabel != nil && selectedDayLabel != label
                        BarMark(
                            x: .value("日期", label),
                            y: .value("Tokens", bucket.uncachedPromptTokens),
                            width: .ratio(rangeDays > 7 ? 0.52 : 0.44)
                        )
                        .foregroundStyle(by: .value("类型", "常规输入"))
                        .opacity(dimmed ? 0.35 : 1.0)

                        BarMark(
                            x: .value("日期", label),
                            y: .value("Tokens", bucket.cachedTokens),
                            width: .ratio(rangeDays > 7 ? 0.52 : 0.44)
                        )
                        .foregroundStyle(by: .value("类型", "缓存命中"))
                        .opacity(dimmed ? 0.35 : 1.0)

                        BarMark(
                            x: .value("日期", label),
                            y: .value("Tokens", bucket.completionTokens),
                            width: .ratio(rangeDays > 7 ? 0.52 : 0.44)
                        )
                        .foregroundStyle(by: .value("类型", "模型输出"))
                        .cornerRadius(3)
                        .opacity(dimmed ? 0.35 : 1.0)
                    }
                }
                .chartForegroundStyleScale([
                    "常规输入": Theme.Chart.prompt,
                    "缓存命中": Theme.Chart.cached,
                    "模型输出": Theme.Chart.completion,
                ])
                .chartXSelection(value: $selectedDayLabel)
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Theme.separator.opacity(0.45))
                        AxisValueLabel {
                            if let count = value.as(Int.self) {
                                Text(compactTokenText(count))
                                    .font(Theme.numericSmall)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks { value in
                        if rangeDays <= 7 || value.index.isMultiple(of: 2) {
                            AxisValueLabel()
                                .font(Theme.numericSmall)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading, spacing: Theme.Spacing.m)
                .frame(minHeight: 192)
                .padding(.vertical, Theme.Spacing.xs)
            } else {
                Text("暂无按日明细；发起写作或世界同步后显示每日趋势。")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, Theme.Spacing.s)
            }
        } header: {
            AppSectionHeader(title: "每日消耗趋势")
        }
    }

    // MARK: - 3. 构成环形图（输入 / 缓存命中 / 输出）

    private var breakdownSection: some View {
        let slices: [(name: String, value: Int, color: Color)] = [
            ("常规输入", ledger.uncachedPromptTokens, Theme.Chart.prompt),
            ("缓存命中", ledger.totalCachedTokens, Theme.Chart.cached),
            ("模型输出", ledger.totalCompletionTokens, Theme.Chart.completion),
        ].filter { $0.value > 0 }
        let sliceTotal = max(1, slices.reduce(0) { $0 + $1.value })

        return Section {
            if !slices.isEmpty {
                HStack(spacing: Theme.Spacing.l) {
                    Chart(slices, id: \.name) { item in
                        SectorMark(
                            angle: .value("Tokens", item.value),
                            innerRadius: .ratio(0.64),
                            angularInset: 2
                        )
                        .cornerRadius(3)
                        .foregroundStyle(item.color)
                    }
                    .chartBackground { _ in
                        VStack(spacing: 2) {
                            Text(percentText(ledger.cacheHitRate))
                                .font(Theme.heading.monospacedDigit())
                                .foregroundStyle(.primary)
                            Text("缓存命中")
                                .font(Theme.badge)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 128, height: 128)

                    VStack(alignment: .leading, spacing: Theme.Spacing.m) {
                        ForEach(slices, id: \.name) { item in
                            let share = Double(item.value) / Double(sliceTotal)
                            HStack(spacing: Theme.Spacing.s) {
                                Circle()
                                    .fill(item.color)
                                    .frame(width: 8, height: 8)
                                Text(item.name)
                                    .font(Theme.labelSmall)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: Theme.Spacing.xs)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(compactTokenText(item.value))
                                        .font(Theme.numeric)
                                        .foregroundStyle(.primary)
                                    Text(percentText(share))
                                        .font(Theme.numericSmall)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, Theme.Spacing.s)
            } else {
                Text("尚无输入/输出构成明细。")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
        } header: {
            AppSectionHeader(title: "消耗构成与缓存节省")
        }
    }

    // MARK: - 4. 按模型消耗排行

    private enum ModelRankingLayout {
        static let maxModels = 6
    }

    private var modelRankingSection: some View {
        let topModels = Array(
            ledger.sortedModels.prefix(ModelRankingLayout.maxModels)
        )
        let maxTotal = max(1, topModels.first?.totalTokens ?? 1)
        return Section {
            if !topModels.isEmpty {
                ForEach(topModels) { item in
                    let ratio = min(1, max(0.03, Double(item.totalTokens) / Double(maxTotal)))
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                            Text(item.displayModel)
                                .font(Theme.labelSmall.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: Theme.Spacing.s)
                            Text(compactTokenText(item.totalTokens))
                                .font(Theme.numeric)
                                .foregroundStyle(.primary)
                                .fixedSize()
                        }

                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Theme.field)
                                Capsule()
                                    .fill(Theme.Chart.prompt)
                                    .frame(width: max(6, proxy.size.width * ratio))
                            }
                        }
                        .frame(height: 5)

                        Text("\(item.provider) · \(item.requestCount) 次 · 缓存命中 \(percentText(item.cacheHitRate))")
                            .font(Theme.metadata)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, Theme.Spacing.xs)
                }
            } else {
                Text("尚无分模型统计记录。")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
            }
        } header: {
            AppSectionHeader(title: "按模型消耗分布")
        }
    }

    // MARK: - 5. 现存正文估算

    private var manuscriptSection: some View {
        Section {
            AppValueRow(
                title: "现存正文估算",
                value: measured ? settingsTokenText(contentTokens) : "计算中…"
            )
            Button {
                measureContent()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "arrow.clockwise")
                    Text("重新统计正文")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
        } header: {
            AppSectionHeader(title: "书稿体量")
        }
        .task { measureContent() }
    }

    private var ioRatioText: String {
        guard ledger.totalCompletionTokens > 0 else { return "—" }
        let ratio = Double(ledger.totalPromptTokens) / Double(ledger.totalCompletionTokens)
        return String(format: "%.1f : 1", ratio)
    }

    private func compactTokenText(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.2fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    private func percentText(_ rate: Double) -> String {
        String(format: "%.0f%%", rate * 100)
    }

    @MainActor
    private func measureContent() {
        measured = false
        let projects = store.activeProjects
        let files = store.fileStore
        var liveOverrides: [String: String] = [:]
        for project in projects {
            if let text = store.loadedSessionManuscriptIfAvailable(for: project.id) {
                liveOverrides[project.id] = text
            }
        }
        Task { @MainActor in
            let total = await Task.detached(priority: .utility) {
                projects.reduce(0) { partial, project in
                    let raw: String
                    if let override = liveOverrides[project.id], !override.isEmpty {
                        raw = override
                    } else if let body = files.loadBody(project.id)?.text, !body.isEmpty {
                        raw = body
                    } else {
                        raw = files.loadPayload(project.id).manuscript
                    }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return partial }
                    return partial + TokenEstimator.estimate(trimmed)
                }
            }.value
            contentTokens = total
            measured = true
        }
    }
}

private struct TokenMetricTile: View {
    let title: String
    let value: String
    let footnote: String
    var indicatorColor: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.xs) {
                if let indicatorColor {
                    Circle()
                        .fill(indicatorColor)
                        .frame(width: 7, height: 7)
                }
                Text(title)
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(Theme.heading.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(footnote)
                .font(Theme.numericSmall)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension TokenUsageDayBucket {
    static func shortLabel(_ dayKey: String) -> String {
        TokenUsageLedger.shortDayLabel(for: dayKey)
    }
}

/// 清零累计用量：独立一节，和统计数字分开。
struct TokenResetSection: View {
    let store: AppStore

    @State private var confirmingReset = false

    var body: some View {
        Section {
            DestructiveActionRow(
                title: "清零累计用量与明细",
                systemImage: "arrow.counterclockwise",
                isEnabled: store.settings.tokenUsageTotal > 0 || store.tokenUsageLedger.totalTokens > 0
            ) {
                confirmingReset = true
            }
        }
        .alert(
            "清零累计 Token 用量与明细？",
            isPresented: $confirmingReset
        ) {
            Button("清零", role: .destructive) {
                store.resetTokenUsage()
                store.toast = "累计用量与明细已清零"
            }
            Button("取消", role: .cancel) {}
        }
    }
}
