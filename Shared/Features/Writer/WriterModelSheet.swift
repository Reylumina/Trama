// 写作台模型与生成快捷浮层：切换已配置服务商、模型、思考档位与温度。

import CoreModelKit
import Foundation
import SwiftUI
import CoreLLMKit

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
        store.settings.providers.filter { store.credentials.isProviderConfigured($0) }
    }

    private var activeProvider: ProviderSetting? {
        if let provider = store.settings.activeProvider,
           store.credentials.isProviderConfigured(provider) {
            return provider
        }
        return configuredProviders.first
    }

    var body: some View {
        NavigationStack {
            formContent
                .settingsFormColumn()
                .navigationTitle("模型与生成")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        SheetConfirmButton(title: "完成") { dismiss() }
                    }
                }
                .task(id: activeProvider?.id) {
                    await resetAndPrefetch()
                }
                .sheet(isPresented: $showingModelPicker) {
                    modelPickerSheet
                }
                .alert("操作失败", isPresented: errorAlertBinding) {
                    Button("好", role: .cancel) { errorMessage = nil }
                } message: {
                    Text(errorMessage ?? "")
                }
                .presentationDetents([.medium, .large])
        }
    }

    private var formContent: some View {
        Form {
            if let provider = activeProvider {
                providerSection
                generationSection(for: provider)
            } else {
                emptyProviderSection
            }
        }
    }

    private var emptyProviderSection: some View {
        Section {
            InlineEmptyState(
                symbol: "key",
                message: "请先在设置中配置 API Key"
            )
        }
    }

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    @ViewBuilder
    private var providerSection: some View {
        if configuredProviders.count > 1 {
            ProviderPickerSection(
                providers: configuredProviders,
                selection: providerSelectionBinding
            )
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
            ModelQuickPickerRow(
                modelTitle: provider.resolvedModel.isEmpty ? provider.kind.displayName : provider.resolvedModel,
                isFetching: isFetchingModels,
                hitTarget: hitTarget
            ) {
                fetchModels(for: provider)
            }

            ThinkingLevelControl(
                capability: capability,
                level: thinkingBinding(for: provider.id),
                hapticsEnabled: store.settings.hapticsEnabled
            )

            TemperatureSliderRow(
                temperature: provider.temperature,
                binding: temperatureBinding(for: provider.id),
                hapticsEnabled: store.settings.hapticsEnabled,
                onCommit: { store.saveSettings() }
            )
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
                store.settings.providers.first { $0.id == providerID }?.effectiveThinkingLevel ?? .off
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
                store.settings.providers.first { $0.id == providerID }?.temperature ?? 0.2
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
    private func resetAndPrefetch() async {
        fetchGeneration &+= 1
        let generation = fetchGeneration
        let expectedID = activeProvider?.id
        models = []
        isFetchingModels = false
        await prefetchSpecsIfNeeded(expectedID: expectedID, generation: generation)
    }

    @MainActor
    private func prefetchSpecsIfNeeded(expectedID: String?, generation: Int) async {
        guard let expectedID,
              let provider = activeProvider,
              provider.id == expectedID,
              store.credentials.isProviderConfigured(provider),
              !store.credentials.environment.thinkingCache.hasCachedSpecs(providerID: provider.id),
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
            await performFetchModels(provider: provider, expectedID: expectedID, generation: gen)
        }
    }

    @MainActor
    private func performFetchModels(
        provider: ProviderSetting,
        expectedID: String,
        generation: Int
    ) async {
        do {
            let client = try store.makeClient(for: provider)
            let list = try await client.listModels()
            guard generation == fetchGeneration,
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
            guard generation == fetchGeneration,
                  activeProvider?.id == expectedID else { return }
            isFetchingModels = false
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = "读取模型失败：\(error.localizedDescription)"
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

private struct ProviderPickerSection: View {
    let providers: [ProviderSetting]
    @Binding var selection: String

    var body: some View {
        Section {
            Picker("服务商", selection: $selection) {
                ForEach(providers) { provider in
                    Text(provider.displayTitle).tag(provider.id)
                }
            }
            .pickerStyle(.menu)
        } header: {
            AppSectionHeader(title: "服务商")
        }
    }
}

private struct ModelQuickPickerRow: View {
    let modelTitle: String
    let isFetching: Bool
    let hitTarget: CGFloat
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text("当前模型")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
                Text(modelTitle)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Theme.Spacing.s)
            Button(action: onTap) {
                if isFetching {
                    ProgressView().controlSize(.small)
                } else {
                    Text("切换模型")
                }
            }
            .buttonStyle(.borderless)
            .disabled(isFetching)
            .frame(minWidth: hitTarget, minHeight: hitTarget)
            .contentShape(Rectangle())
        }
    }
}

private struct TemperatureSliderRow: View {
    let temperature: Double
    let binding: Binding<Double>
    let hapticsEnabled: Bool
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack {
                Text("温度")
                Spacer(minLength: 0)
                Text(String(format: "%.2f", temperature))
                    .font(Theme.numeric)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            TactileSlider(
                value: binding,
                in: 0...2,
                step: 0.05,
                showTicks: false,
                hapticsEnabled: hapticsEnabled,
                onEditingChanged: { editing in
                    if !editing { onCommit() }
                }
            )
        }
        .padding(.vertical, Theme.Spacing.xs)
    }
}
