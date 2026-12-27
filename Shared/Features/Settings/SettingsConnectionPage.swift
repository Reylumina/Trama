// 设置二级页「连接与模型」：当前 AI 服务商、服务商列表及生成参数入口。
//
// 本页只提供当前服务商查看、切换与编辑入口，详细参数收拢至三级页面。

import CoreLLMKit
import SwiftUI
import UIKit

struct SettingsConnectionPage: View {
    let store: AppStore

    @State private var editingProvider: ProviderSetting?
    @State private var isTesting = false
    @State private var testMessage: String?
    @State private var testFailed = false
    @State private var connectionTestTask: Task<Void, Never>?
    /// 编辑页保存后递增，触发当前服务商可用状态刷新。
    @State private var keyRevision = 0

    var body: some View {
        List {
            currentSection
            providersSection
            SettingsConnectionExtraSection(store: store)
            advancedSection
        }
        .listStyle(.insetGrouped)
        .settingsFormColumn()
        .navigationTitle("连接与模型")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingProvider) { provider in
            ProviderEditorView(store: store, provider: provider) {
                keyRevision += 1
            }
        }
        .onDisappear {
            connectionTestTask?.cancel()
            connectionTestTask = nil
        }
    }

    // MARK: - 当前使用

    private var currentSection: some View {
        Section {
            CurrentProviderStatusRow(
                provider: store.settings.activeProvider,
                hasActiveKey: hasActiveKey,
                activeProviderName: activeProviderName
            )

            ConnectionTestButtonRow(
                isTesting: isTesting,
                isDisabled: isTesting || store.settings.activeProvider == nil,
                action: testActiveConnection
            )

            if let testMessage {
                AppStatusLine(
                    kind: testFailed ? .failure : .success,
                    text: testMessage
                )
                .listRowSeparator(.hidden)
            }
        } header: {
            AppSectionHeader(title: "当前使用")
        }
    }

    // MARK: - AI服务商

    private var providersSection: some View {
        Section {
            ForEach(store.settings.providers) { provider in
                providerRow(provider)
            }

            AddProviderMenuRow(
                onAddCustom: { editingProvider = ProviderSetting(kind: .openAICompatible, preset: .custom) },
                onAddPreset: { preset in editingProvider = ProviderSetting(kind: .openAICompatible, preset: preset) },
                onAddKind: { kind in editingProvider = ProviderSetting(kind: kind) }
            )
        } header: {
            AppSectionHeader(title: "AI服务商")
        }
    }

    private func providerRow(_ provider: ProviderSetting) -> some View {
        ConnectionProviderRow(
            provider: provider,
            isActive: isActive(provider),
            onEdit: { editingProvider = provider },
            onSetActive: { setActive(provider) }
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            deleteSwipeAction(for: provider)
        }
    }

    @ViewBuilder
    private func deleteSwipeAction(for provider: ProviderSetting) -> some View {
        if !store.isLockedProvider(provider) {
            Button(role: .destructive) {
                store.deleteProvider(provider)
                store.feedback.toast = "已删除 \(provider.displayTitle)"
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    // MARK: - 生成参数

    private var advancedSection: some View {
        Section {
            NavigationLink {
                ContextBudgetPage(store: store)
            } label: {
                SettingsLabelRow(
                    title: "长上下文预算",
                    detail: outputBudgetShortLabel
                )
            }
        } header: {
            AppSectionHeader(title: "生成参数")
        }
    }

    // MARK: - 小件

    @MainActor
    private func isActive(_ provider: ProviderSetting) -> Bool {
        store.settings.activeProviderID == provider.id
    }

    @MainActor
    private var hasActiveKey: Bool {
        _ = keyRevision
        guard let provider = store.settings.activeProvider else { return false }
        return !provider.requiresAPIKey || !store.credentials.apiKey(for: provider).isEmpty
    }

    @MainActor
    private var activeProviderName: String {
        guard let provider = store.settings.activeProvider else { return "尚未选择AI服务商" }
        let model = provider.resolvedModel
        return "\(provider.displayTitle)（\(model.isEmpty ? "未填写模型" : model)）"
    }

    private var outputBudgetShortLabel: String {
        let value = store.settings.reservedOutputTokens
        if value >= 1_000 {
            return "输出 \(Int((Double(value) / 1_000).rounded()))K"
        }
        return "输出 \(value)"
    }

    // MARK: - 动作

    @MainActor
    private func setActive(_ provider: ProviderSetting) {
        store.selectActiveProvider(id: provider.id)
        testMessage = nil
        testFailed = false
        store.feedback.toast = "当前 AI 服务商：\(provider.displayTitle)"
    }

    @MainActor
    private func testActiveConnection() {
        guard !isTesting else { return }
        let testedID = store.settings.activeProviderID
        isTesting = true
        testMessage = nil
        testFailed = false
        connectionTestTask?.cancel()
        connectionTestTask = Task { @MainActor in
            defer {
                isTesting = false
                connectionTestTask = nil
            }
            do {
                let client = try store.clientForActiveProvider()
                try await client.testConnection()
                guard !Task.isCancelled else { return }
                if store.settings.activeProviderID == testedID {
                    testMessage = "连接成功"
                    testFailed = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                if store.settings.activeProviderID == testedID {
                    testMessage = error.localizedDescription
                    testFailed = true
                }
            }
        }
    }
}

// MARK: - AI服务商行

/// AI服务商列表的一行：点按进编辑，从左侧滑动设为当前。
private struct ConnectionProviderRow: View {
    let provider: ProviderSetting
    let isActive: Bool
    let onEdit: () -> Void
    let onSetActive: () -> Void

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        Button(action: onEdit) {
            HStack(alignment: .center, spacing: Theme.Spacing.m) {
                ProviderIcon(
                    kind: provider.kind,
                    baseURL: provider.baseURL,
                    preset: provider.resolvedPreset,
                    tint: isActive ? palette.accent : .secondary
                )
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    titleLine

                    Text(provider.resolvedModel.isEmpty ? "未填写模型" : provider.resolvedModel)
                        .font(Theme.labelSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: Theme.Spacing.s)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading) {
            if !isActive {
                Button("设为当前") { onSetActive() }
                    .tint(palette.accent)
            }
        }
        .contextMenu {
            Button("编辑") { onEdit() }
            if !isActive {
                Button("设为当前AI服务商") { onSetActive() }
            }
        }
    }

    private var titleLine: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text(provider.displayTitle)
                .font(Theme.label)
                .foregroundStyle(.primary)
            if isActive {
                StatusPill(text: "当前", tone: .accent)
            }
            if !provider.enabled {
                StatusPill(text: "已停用")
            }
        }
    }
}

private struct CurrentProviderStatusRow: View {
    let provider: ProviderSetting?
    let hasActiveKey: Bool
    let activeProviderName: String

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            if let provider {
                ProviderIcon(
                    kind: provider.kind,
                    baseURL: provider.baseURL,
                    preset: provider.resolvedPreset,
                    tint: hasActiveKey ? palette.accent : AppTone.warning.color
                )
                Text(activeProviderName)
                    .font(Theme.label)
                    .lineLimit(2)
                    .truncationMode(.middle)
            } else {
                Label("尚未选择 AI 服务商", systemImage: "bolt.horizontal.circle")
                    .font(Theme.label)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.s)
            StatusPill(
                text: hasActiveKey ? "可用" : "缺 Key",
                tone: hasActiveKey ? .success : .warning
            )
        }
        .contentShape(Rectangle())
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }
}

private struct ConnectionTestButtonRow: View {
    let isTesting: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.s) {
                if isTesting {
                    ProgressView().controlSize(.small)
                }
                Text(isTesting ? "正在测试…" : "测试连接")
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
        .disabled(isDisabled)
    }
}

private struct AddProviderMenuRow: View {
    let onAddCustom: () -> Void
    let onAddPreset: (OpenAICompatiblePreset) -> Void
    let onAddKind: (ProviderKind) -> Void

    var body: some View {
        Menu {
            Button("自定义 OpenAI 兼容", action: onAddCustom)
            Section("常用兼容预设") { presetMenuItems }
            Section("原生协议") { nativeKindMenuItems }
        } label: {
            HStack(spacing: Theme.Spacing.s) {
                Image(systemName: "plus.circle")
                Text("添加服务商")
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
    }

    private var presetMenuItems: some View {
        ForEach([OpenAICompatiblePreset.openAI, .kimi, .zai, .qwen, .miniMax]) { preset in
            Button(preset.title) { onAddPreset(preset) }
        }
    }

    private var nativeKindMenuItems: some View {
        ForEach([ProviderKind.deepseek, .anthropic, .gemini, .openRouter]) { kind in
            Button(kind.displayName) { onAddKind(kind) }
        }
    }
}
