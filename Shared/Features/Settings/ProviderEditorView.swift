// AI服务商编辑页：类型、地址、模型、生成参数、API Key 与连通性测试。
//
// 字段编辑先落在本地 draft，点「保存」或「保存并设为当前」才写回 AppStore；API Key 走 Keychain。
// 界面只显示掩码，清除 Key 确认后即时生效。测试连接与保存解耦：失败不清空表单，也不阻止保存。

import SwiftUI
import Foundation

struct ProviderEditorView: View {
    @Environment(\.dismiss) private var dismiss

    private let store: AppStore
    private let onSaved: () -> Void

    @State private var original: ProviderSetting
    @State private var draft: ProviderSetting
    /// 新输入的 Key。留空表示不修改已有的。
    @State private var keyInput: String = ""
    @State private var statusText: String?
    @State private var statusKind: AppStatusLine.Kind = .info
    @State private var isBusy = false
    @State private var isTesting = false
    @State private var models: [String] = []
    @State private var showingModelPicker = false
    /// 统一由单一待确认状态驱动对话框，避免同一视图挂载多个 `.alert`。
    @State private var pendingConfirmation: EditorConfirmation?
    /// Keychain 变更不触发 Observation，修改 Key 后通过该状态触发视图刷新。
    @State private var keyRevision = 0
    @State private var metadataRevision = 0

    private enum EditorConfirmation {
        case discard
        case clearKey
    }

    init(store: AppStore, provider: ProviderSetting, onSaved: @escaping () -> Void) {
        self.store = store
        self.onSaved = onSaved
        _original = State(initialValue: provider)
        _draft = State(initialValue: provider)
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                generationSection
                keySection
                actionSection
                dangerSection
            }
            .navigationTitle(draft.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(hasChanges)
            .task(id: "\(draft.id)|\(draft.wireBaseURL)") {
                await prefetchModelMetadata()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton {
                        if hasChanges {
                            pendingConfirmation = .discard
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    SheetConfirmButton(title: "保存") { save() }
                        .disabled(isBusy)
                }
            }
            .sheet(isPresented: $showingModelPicker) {
                ModelPickerSheet(
                    models: models,
                    currentModel: draft.resolvedModel
                ) { picked in
                    draft.model = picked
                    draft.thinkingLevel = draft.effectiveThinkingLevel
                }
            }
            .alert(
                confirmationTitle,
                isPresented: confirmationBinding
            ) {
                switch pendingConfirmation {
                case .discard:
                    Button("放弃修改", role: .destructive) { dismiss() }
                    Button("继续编辑", role: .cancel) {}
                case .clearKey:
                    Button("清除 Key", role: .destructive) { clearKey() }
                    Button("取消", role: .cancel) {}
                case nil:
                    Button("取消", role: .cancel) {}
                }
            }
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
            get: { draft.resolvedPreset ?? .custom },
            set: { preset in
                let previous = draft.resolvedPreset ?? .custom
                draft.preset = preset
                if let proto = draft.wireProtocol, !preset.supportedWireProtocols.contains(proto) {
                    draft.wireProtocol = .chatCompletions
                }
                if preset == .custom {
                    // 从内置预设切回「自定义」时清空预设地址与模型，避免残留干扰。
                    if previous != .custom {
                        draft.baseURL = ""
                        draft.model = ""
                    }
                } else {
                    draft.baseURL = preset.baseURL(for: draft.effectiveWireProtocol)
                    if !preset.defaultModel.isEmpty {
                        draft.model = preset.defaultModel
                    }
                }
                models = []
                keyInput = ""
                draft.thinkingLevel = draft.effectiveThinkingLevel
            }
        )
    }

    private var wireProtocolBinding: Binding<OpenAIWireProtocol> {
        Binding(
            get: { draft.effectiveWireProtocol },
            set: {
                draft.applyWireProtocol($0)
                draft.thinkingLevel = draft.effectiveThinkingLevel
            }
        )
    }

    private var connectionSection: some View {
        Section {
            HStack(spacing: Theme.Spacing.m) {
                ProviderIcon(
                    kind: draft.kind,
                    baseURL: draft.baseURL,
                    preset: draft.resolvedPreset
                )
                Text("类型")
                Spacer(minLength: Theme.Spacing.s)
                Text(draft.kind.displayName)
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: Theme.Layout.rowContentHeight)

            if draft.kind == .openAICompatible {
                Picker("服务端点", selection: presetBinding) {
                    ForEach(OpenAICompatiblePreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.menu)
            }

            if draft.supportedWireProtocols.count > 1 {
                Picker("接口协议", selection: wireProtocolBinding) {
                    ForEach(draft.supportedWireProtocols) { proto in
                        Text(proto.title).tag(proto)
                    }
                }
                .pickerStyle(.menu)
            }

            AppTextField(
                title: "服务地址",
                text: $draft.baseURL,
                placeholder: draft.kind.defaultBaseURL.isEmpty
                    ? "https://host/v1"
                    : draft.kind.defaultBaseURL,
                keyboard: .URL
            )

            AppTextField(
                title: "模型",
                text: $draft.model,
                placeholder: "模型名"
            )

            Button {
                loadModels()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    if isBusy && !isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.circle")
                    }
                    Text(models.isEmpty ? "从服务端读取模型列表" : "重新读取模型列表")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
            .disabled(isBusy)
        } header: {
            AppSectionHeader(title: "连接")
        }
    }

    // MARK: - 生成

    private var generationSection: some View {
        _ = metadataRevision
        let capability = draft.thinkingCapability
        return Section {
            Toggle("启用此服务商", isOn: $draft.enabled)
            Toggle("流式输出", isOn: $draft.stream)

            ThinkingLevelControl(
                capability: capability,
                level: thinkingBinding,
                hapticsEnabled: store.settings.hapticsEnabled
            )

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("温度")
                    Spacer(minLength: 0)
                    Text(String(format: "%.2f", draft.temperature))
                        .font(Theme.numeric)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                TactileSlider(
                    value: $draft.temperature,
                    in: 0...2,
                    step: 0.05,
                    showTicks: false
                )
            }
            .padding(.vertical, Theme.Spacing.xs)
        } header: {
            AppSectionHeader(title: "生成")
        }
    }

    private var thinkingBinding: Binding<ThinkingLevel> {
        Binding(
            get: { draft.effectiveThinkingLevel },
            set: { level in
                draft.thinkingLevel = draft.thinkingCapability.normalize(level)
            }
        )
    }

    // MARK: - API Key

    private var keySection: some View {
        Section {
            AppValueRow(title: "当前 Key", value: storedKeyDisplay)

            AppSecureField(
                title: keyInput.isEmpty ? "API Key" : "新 API Key",
                text: $keyInput,
                placeholder: storedKey.isEmpty ? "粘贴 API Key" : "留空表示不修改"
            )
        }
    }

    // MARK: - 动作

    private var actionSection: some View {
        Section {
            Button {
                testConnection()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "bolt.horizontal")
                    }
                    Text(isTesting ? "正在测试…" : "测试连接")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
            .disabled(isBusy)

            if let statusText {
                AppStatusLine(kind: statusKind, text: statusText)
                    .listRowSeparator(.hidden)
            }

            Button {
                activate()
            } label: {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: "checkmark.circle")
                    Text(isActive ? "已设为当前AI服务商" : "保存并设为当前AI服务商")
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(minHeight: Theme.Layout.rowContentHeight)
            }
            .disabled(isActive || isBusy)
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
                isEnabled: !storedKey.isEmpty
            ) {
                pendingConfirmation = .clearKey
            }
        }
    }

    // MARK: - 计算属性

    @MainActor
    private var isActive: Bool {
        store.settings.activeProviderID == draft.id
    }

    private var hasChanges: Bool {
        draft != original || !keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @MainActor
    private var storedKey: String {
        _ = keyRevision
        return store.apiKey(for: draft)
    }

    @MainActor
    private var storedKeyDisplay: String {
        storedKey.isEmpty ? "未填写" : ProviderEditorView.maskKey(storedKey)
    }

    @MainActor
    private var effectiveKey: String {
        let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? storedKey : typed
    }

    /// 常见 `sk-` Key 显示为 `sk-••••1234`；空串原样返回。
    static func maskKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefix = trimmed.hasPrefix("sk-") ? "sk-" : String(trimmed.prefix(2))
        let suffix = trimmed.count > 4 ? String(trimmed.suffix(4)) : ""
        return prefix + "••••" + suffix
    }

    // MARK: - 网络

    /// 基于当前编辑中的配置构建临时客户端，不修改当前生效的 AI 服务商。
    @MainActor
    private func makeClient() throws -> any LLMClient {
        try store.makeClient(for: draft, apiKeyOverride: effectiveKey)
    }

    @MainActor
    private func prefetchModelMetadata() async {
        guard !draft.requiresAPIKey || !storedKey.isEmpty else { return }
        guard !ModelThinkingCache.shared.hasCachedSpecs(providerID: draft.id) else { return }
        guard let client = try? makeClient() else { return }
        let list = try? await client.listModels()
        metadataRevision += 1
        if models.isEmpty, let list, !list.isEmpty {
            models = list
        }
    }

    @MainActor
    private func testConnection() {
        guard !isBusy else { return }
        isTesting = true
        isBusy = true
        statusText = "正在测试连接…"
        statusKind = .progress
        Task { @MainActor in
            do {
                let client = try makeClient()
                try await client.testConnection()
                let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                statusText = typed.isEmpty ? "连接成功" : "连接成功（点保存后写入 API Key）"
                statusKind = .success
            } catch {
                statusText = "连接失败：\(error.localizedDescription)"
                statusKind = .failure
            }
            isBusy = false
            isTesting = false
        }
    }

    @MainActor
    private func loadModels() {
        guard !isBusy else { return }
        if draft.requiresAPIKey, effectiveKey.isEmpty {
            statusText = "先填 API Key，再读取模型列表"
            statusKind = .failure
            return
        }
        isBusy = true
        statusText = "正在读取模型列表…"
        statusKind = .progress
        Task { @MainActor in
            do {
                let client = try makeClient()
                let list = try await client.listModels()
                metadataRevision += 1
                models = list
                if list.isEmpty {
                    statusText = "服务端没有返回任何模型"
                    statusKind = .failure
                } else {
                    if draft.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let first = list.first {
                        draft.model = first
                    }
                    draft.thinkingLevel = draft.effectiveThinkingLevel
                    statusText = "读取到 \(list.count) 个模型"
                    statusKind = .success
                    showingModelPicker = true
                }
            } catch {
                statusText = "读取失败：\(error.localizedDescription)"
                statusKind = .failure
            }
            isBusy = false
        }
    }

    // MARK: - 保存

    @MainActor
    @discardableResult
    private func commit() -> Bool {
        var normalized = draft
        normalized.baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.baseURL.isEmpty {
            normalized.baseURL = normalized.preset?.baseURL(for: normalized.effectiveWireProtocol)
                ?? normalized.kind.defaultBaseURL
        }
        normalized.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.thinkingLevel = normalized.effectiveThinkingLevel
        guard let url = URL(string: normalized.baseURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              !(url.host?.isEmpty ?? true)
        else {
            statusText = "Base URL 格式无效，请填写 http:// 或 https:// 开头的地址"
            statusKind = .failure
            return false
        }
        draft = normalized

        store.upsertProvider(draft)
        let typed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            store.setAPIKey(typed, for: draft)
            keyInput = ""
            keyRevision += 1
        }
        return true
    }

    @MainActor
    private func save() {
        guard commit() else { return }
        original = draft
        onSaved()
        dismiss()
    }

    @MainActor
    private func activate() {
        guard commit() else { return }
        store.selectActiveProvider(id: draft.id)
        original = draft
        onSaved()
        statusText = "已设为当前AI服务商"
        statusKind = .success
    }

    @MainActor
    private func clearKey() {
        store.setAPIKey("", for: draft)
        keyInput = ""
        keyRevision += 1
        statusText = "已清除这个AI服务商的 Key"
        statusKind = .success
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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton(title: "关闭") { dismiss() }
                }
            }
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
