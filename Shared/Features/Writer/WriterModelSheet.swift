// 写作台模型与生成快捷浮层：切换已配置服务商、模型、思考档位与温度。

import Foundation
import SwiftUI

struct WriterModelQuickSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var metadataRevision = 0
    @State private var fetchGeneration = 0
    @State private var models: [String] = []
    @State private var isFetchingModels = false
    @State private var showingModelPicker = false
    @State private var errorMessage: String?

    @ScaledMetric(relativeTo: .body) private var hitTarget: CGFloat = Theme.Layout.hitTarget

    private var configuredProviders: [ProviderSetting] {
        store.settings.providers.filter { store.isProviderConfigured($0) }
    }

    private var activeProvider: ProviderSetting? {
        if let provider = store.settings.activeProvider,
           store.isProviderConfigured(provider) {
            return provider
        }
        return configuredProviders.first
    }

    var body: some View {
        NavigationStack {
            Form {
                if let provider = activeProvider {
                    providerSection
                    generationSection(for: provider)
                } else {
                    Section {
                        InlineEmptyState(
                            symbol: "key",
                            message: "请先在设置中配置 API Key"
                        )
                    }
                }
            }
            .settingsFormColumn()
            .navigationTitle("模型与生成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    SheetConfirmButton(title: "完成") { dismiss() }
                }
            }
            .task(id: activeProvider?.id) {
                fetchGeneration &+= 1
                let generation = fetchGeneration
                let expectedID = activeProvider?.id
                models = []
                isFetchingModels = false
                await prefetchSpecsIfNeeded(expectedID: expectedID, generation: generation)
            }
            .sheet(isPresented: $showingModelPicker) {
                modelPickerSheet
            }
            .alert(
                "操作失败",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder
    private var providerSection: some View {
        if configuredProviders.count > 1 {
            Section {
                Picker("服务商", selection: providerSelectionBinding) {
                    ForEach(configuredProviders) { provider in
                        Text(provider.displayTitle).tag(provider.id)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                AppSectionHeader(title: "服务商")
            }
        }
    }

    private var providerSelectionBinding: Binding<String> {
        Binding(
            get: { activeProvider?.id ?? "" },
            set: { store.selectActiveProvider(id: $0) }
        )
    }

    private func generationSection(for provider: ProviderSetting) -> some View {
        let capability = thinkingCapability(for: provider)
        return Section {
            HStack(spacing: Theme.Spacing.s) {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text("当前模型")
                        .font(Theme.metadata)
                        .foregroundStyle(.secondary)
                    Text(provider.resolvedModel.isEmpty ? provider.kind.displayName : provider.resolvedModel)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Theme.Spacing.s)
                Button {
                    fetchModels(for: provider)
                } label: {
                    if isFetchingModels {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("切换模型")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(isFetchingModels)
                .frame(minWidth: hitTarget, minHeight: hitTarget)
                .contentShape(Rectangle())
            }

            ThinkingLevelControl(
                capability: capability,
                level: thinkingBinding(for: provider.id),
                hapticsEnabled: store.settings.hapticsEnabled
            )

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("温度")
                    Spacer(minLength: 0)
                    Text(String(format: "%.2f", provider.temperature))
                        .font(Theme.numeric)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                TactileSlider(
                    value: temperatureBinding(for: provider.id),
                    in: 0...2,
                    step: 0.05,
                    showTicks: false,
                    hapticsEnabled: store.settings.hapticsEnabled,
                    onEditingChanged: { editing in
                        if !editing { store.saveSettings() }
                    }
                )
            }
            .padding(.vertical, Theme.Spacing.xs)
        } header: {
            AppSectionHeader(title: "模型与生成")
        }
    }

    private var modelPickerSheet: some View {
        let providerID = activeProvider?.id ?? ""
        return ModelPickerSheet(
            models: models,
            currentModel: activeProvider?.resolvedModel ?? ""
        ) { picked in
            applyModel(picked, providerID: providerID)
        }
    }

    private func thinkingCapability(for provider: ProviderSetting) -> ThinkingCapability {
        _ = metadataRevision
        return provider.thinkingCapability
    }

    private func thinkingBinding(for providerID: String) -> Binding<ThinkingLevel> {
        Binding(
            get: {
                guard let provider = store.settings.providers.first(where: { $0.id == providerID }) else {
                    return .off
                }
                return provider.effectiveThinkingLevel
            },
            set: { level in
                store.updateProvider(id: providerID) { provider in
                    provider.thinkingLevel = provider.thinkingCapability.normalize(level)
                }
            }
        )
    }

    private func temperatureBinding(for providerID: String) -> Binding<Double> {
        Binding(
            get: {
                store.settings.providers.first(where: { $0.id == providerID })?.temperature ?? 0.2
            },
            set: { value in
                guard let index = store.settings.providers.firstIndex(where: { $0.id == providerID }) else {
                    return
                }
                store.settings.providers[index].temperature = value
            }
        )
    }

    @MainActor
    private func prefetchSpecsIfNeeded(expectedID: String?, generation: Int) async {
        guard let expectedID,
              let provider = activeProvider,
              provider.id == expectedID,
              store.isProviderConfigured(provider),
              !ModelThinkingCache.shared.hasCachedSpecs(providerID: provider.id),
              let client = try? store.makeClient(for: provider) else { return }
        _ = try? await client.listModels()
        guard !Task.isCancelled,
              generation == fetchGeneration,
              activeProvider?.id == expectedID else { return }
        metadataRevision += 1
    }

    @MainActor
    private func fetchModels(for provider: ProviderSetting) {
        guard !isFetchingModels else { return }
        let expectedID = provider.id
        fetchGeneration &+= 1
        let gen = fetchGeneration
        isFetchingModels = true
        Task { @MainActor in
            do {
                let client = try store.makeClient(for: provider)
                let list = try await client.listModels()
                guard gen == fetchGeneration,
                      activeProvider?.id == expectedID else { return }
                isFetchingModels = false
                guard !Task.isCancelled else { return }
                metadataRevision += 1
                guard !list.isEmpty else {
                    errorMessage = "服务端没有返回任何模型"
                    return
                }
                models = list
                showingModelPicker = true
            } catch {
                guard gen == fetchGeneration,
                      activeProvider?.id == expectedID else { return }
                isFetchingModels = false
                guard !Task.isCancelled, !error.isLLMCancellation else { return }
                errorMessage = "读取模型失败：\(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func applyModel(_ model: String, providerID: String) {
        store.updateProvider(id: providerID) { provider in
            provider.model = model
            provider.thinkingLevel = provider.effectiveThinkingLevel
        }
    }
}
