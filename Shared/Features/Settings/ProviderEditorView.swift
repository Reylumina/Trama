// AI服务商编辑页：类型、地址、模型、生成参数、API Key 与连通性测试。
//
// 字段编辑先落在本地 draft，点「保存」或「保存并设为当前」才写回 AppStore；API Key 走 Keychain。
// 界面只显示掩码，清除 Key 确认后即时生效。测试连接与保存解耦：失败不清空表单，也不阻止保存。

import SwiftUI
import Foundation
import CoreLLMKit

struct ProviderEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var viewModel: ProviderEditorViewModel
    @State private var showingModelPicker = false
    @State private var modelsTask: Task<Void, Never>?
    @State private var testTask: Task<Void, Never>?
    /// 统一由单一待确认状态驱动对话框，避免同一视图挂载多个 `.alert`。
    @State private var pendingConfirmation: EditorConfirmation?

    private enum EditorConfirmation {
        case discard
        case clearKey
    }

    init(store: AppStore, provider: ProviderSetting, onSaved: @escaping () -> Void) {
        _viewModel = State(
            initialValue: ProviderEditorViewModel(
                store: store,
                provider: provider,
                onSaved: onSaved
            )
        )
    }

    var body: some View {
        @Bindable var viewModel = viewModel
        NavigationStack {
            Form {
                connectionSection
                generationSection
                keySection
                actionSection
                dangerSection
            }
            .navigationTitle(viewModel.draft.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(viewModel.hasChanges)
            .task(id: "\(viewModel.draft.id)|\(viewModel.draft.wireBaseURL)") {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await viewModel.prefetchModelMetadata()
            }
            .toolbar { toolbarContent }
            .sheet(isPresented: $showingModelPicker) {
                modelPickerSheet
            }
            .onDisappear {
                modelsTask?.cancel()
                modelsTask = nil
                testTask?.cancel()
                testTask = nil
            }
            .alert(confirmationTitle, isPresented: confirmationBinding) {
                confirmationAlertActions
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            SheetCloseButton { requestClose() }
        }
        ToolbarItem(placement: .confirmationAction) {
            SheetConfirmButton(title: "保存") { save() }
                .disabled(viewModel.isBusy)
        }
    }

    private func requestClose() {
        if viewModel.hasChanges {
            pendingConfirmation = .discard
        } else {
            dismiss()
        }
    }

    private var modelPickerSheet: some View {
        ModelPickerSheet(
            models: viewModel.models,
            currentModel: viewModel.draft.resolvedModel
        ) { picked in
            viewModel.pickModel(picked)
        }
    }

    @ViewBuilder
    private var confirmationAlertActions: some View {
        switch pendingConfirmation {
        case .discard:
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        case .clearKey:
            Button("清除 Key", role: .destructive) { viewModel.clearKey() }
            Button("取消", role: .cancel) {}
        case nil:
            Button("取消", role: .cancel) {}
        }
    }

    private var confirmationTitle: String {
        switch pendingConfirmation {
        case .discard: return "放弃未保存的修改？"
        case .clearKey: return "清除这个AI服务商的 API Key？"
        case nil: return ""
        }
    }

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingConfirmation != nil },
            set: { if !$0 { pendingConfirmation = nil } }
        )
    }

    // MARK: - 连接

    private var presetBinding: Binding<OpenAICompatiblePreset> {
        Binding(
            get: { viewModel.draft.resolvedPreset ?? .custom },
            set: { viewModel.applyPreset($0) }
        )
    }

    private var wireProtocolBinding: Binding<OpenAIWireProtocol> {
        Binding(
            get: { viewModel.draft.effectiveWireProtocol },
            set: { viewModel.applyWireProtocol($0) }
        )
    }

    private var connectionSection: some View {
        @Bindable var viewModel = viewModel
        return Section {
            ProviderTypeRow(
                kind: viewModel.draft.kind,
                baseURL: viewModel.draft.baseURL,
                preset: viewModel.draft.resolvedPreset
            )

            if viewModel.draft.kind == .openAICompatible {
                presetPicker
            }

            if viewModel.draft.supportedWireProtocols.count > 1 {
                wireProtocolPicker
            }

            AppTextField(
                title: "服务地址",
                text: $viewModel.draft.baseURL,
                placeholder: viewModel.draft.kind.defaultBaseURL.isEmpty
                    ? "https://host/v1"
                    : viewModel.draft.kind.defaultBaseURL,
                keyboard: .URL
            )

            AppTextField(
                title: "模型",
                text: $viewModel.draft.model,
                placeholder: "模型名"
            )

            EditorActionRow(
                title: viewModel.models.isEmpty ? "从服务端读取模型列表" : "重新读取模型列表",
                systemImage: "arrow.down.circle",
                isLoading: viewModel.isBusy && !viewModel.isTesting,
                isDisabled: viewModel.isBusy,
                action: loadModels
            )
        } header: {
            AppSectionHeader(title: "连接")
        }
    }

    private var presetPicker: some View {
        Picker("服务端点", selection: presetBinding) {
            ForEach(OpenAICompatiblePreset.allCases) { preset in
                Text(preset.title).tag(preset)
            }
        }
        .pickerStyle(.menu)
    }

    private var wireProtocolPicker: some View {
        Picker("接口协议", selection: wireProtocolBinding) {
            ForEach(viewModel.draft.supportedWireProtocols) { proto in
                Text(proto.title).tag(proto)
            }
        }
        .pickerStyle(.menu)
    }

    // MARK: - 生成

    private var generationSection: some View {
        @Bindable var viewModel = viewModel
        let capability = viewModel.thinkingCapability
        return Section {
            Toggle("启用此服务商", isOn: $viewModel.draft.enabled)
            Toggle("流式输出", isOn: $viewModel.draft.stream)

            ThinkingLevelControl(
                capability: capability,
                level: thinkingBinding,
                hapticsEnabled: viewModel.hapticsEnabled
            )

            ProviderSliderRow(
                title: "温度",
                valueText: String(format: "%.2f", viewModel.draft.temperature),
                value: $viewModel.draft.temperature,
                range: 0...2,
                step: 0.05
            )
        } header: {
            AppSectionHeader(title: "生成")
        }
    }

    private var thinkingBinding: Binding<ThinkingLevel> {
        Binding(
            get: { viewModel.thinkingCapability.normalize(viewModel.draft.thinkingLevel) },
            set: { level in
                viewModel.draft.thinkingLevel = viewModel.thinkingCapability.normalize(level)
            }
        )
    }

    // MARK: - API Key

    private var keySection: some View {
        @Bindable var viewModel = viewModel
        return Section {
            AppValueRow(title: "当前 Key", value: viewModel.storedKeyDisplay)

            AppSecureField(
                title: viewModel.keyInput.isEmpty ? "API Key" : "新 API Key",
                text: $viewModel.keyInput,
                placeholder: viewModel.hasStoredKey ? "留空表示不修改" : "粘贴 API Key"
            )
        }
    }

    // MARK: - 动作

    private var actionSection: some View {
        Section {
            EditorActionRow(
                title: viewModel.isTesting ? "正在测试…" : "测试连接",
                systemImage: "bolt.horizontal",
                isLoading: viewModel.isTesting,
                isDisabled: viewModel.isBusy,
                action: testConnection
            )

            if let statusText = viewModel.statusText {
                AppStatusLine(kind: viewModel.statusKind, text: statusText)
                    .listRowSeparator(.hidden)
            }

            EditorActionRow(
                title: viewModel.isActive ? "已设为当前AI服务商" : "保存并设为当前AI服务商",
                systemImage: "checkmark.circle",
                isLoading: false,
                isDisabled: viewModel.isActive || viewModel.isBusy,
                action: activate
            )
        } header: {
            AppSectionHeader(title: "状态")
        }
    }

    // MARK: - 危险动作

    private var dangerSection: some View {
        Section {
            DestructiveActionRow(
                title: "清除这个AI服务商的 API Key",
                systemImage: "key.slash",
                isEnabled: viewModel.hasStoredKey
            ) {
                pendingConfirmation = .clearKey
            }
        }
    }

    private func loadModels() {
        modelsTask?.cancel()
        modelsTask = Task { @MainActor in
            let loaded = await viewModel.fetchModels()
            guard !Task.isCancelled else { return }
            if loaded {
                showingModelPicker = true
            }
            modelsTask = nil
        }
    }

    private func testConnection() {
        testTask?.cancel()
        testTask = Task { @MainActor in
            await viewModel.testConnection()
            testTask = nil
        }
    }

    private func save() {
        if viewModel.save() {
            dismiss()
        }
    }

    private func activate() {
        _ = viewModel.activate()
    }
}

private struct ProviderTypeRow: View {
    let kind: ProviderKind
    let baseURL: String
    let preset: OpenAICompatiblePreset?

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            ProviderIcon(
                kind: kind,
                baseURL: baseURL,
                preset: preset
            )
            Text("类型")
            Spacer(minLength: Theme.Spacing.s)
            Text(kind.displayName)
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }
}

private struct ProviderSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack {
                Text(title)
                Spacer(minLength: 0)
                Text(valueText)
                    .font(Theme.numeric)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            TactileSlider(
                value: $value,
                in: range,
                step: step,
                showTicks: false
            )
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}

private struct EditorActionRow: View {
    let title: String
    let systemImage: String
    let isLoading: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.s) {
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                }
                Text(title)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
        .disabled(isDisabled)
    }
}

/// 服务端模型列表选择器，包含搜索过滤功能。
struct ModelPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorialPalette) private var palette

    let models: [String]
    var currentModel: String = ""
    let onPick: (String) -> Void

    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered, id: \.self) { model in
                    modelRow(model)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .pageBackground()
            .searchable(text: $query, prompt: "搜索模型")
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("选择模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            SheetCloseButton(title: "关闭") { dismiss() }
        }
    }

    private func modelRow(_ model: String) -> some View {
        Button {
            onPick(model)
            dismiss()
        } label: {
            HStack(spacing: Theme.Spacing.s) {
                Text(model)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Theme.Spacing.s)
                if model == currentModel {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .accessibilityLabel("当前")
                }
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
        .buttonStyle(.plain)
    }

    private var filtered: [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return models }
        return models.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }
}
