// 写作台模型与生成快捷浮层：切换已配置服务商、模型、思考档位与温度。

import CoreLLMKit
import CoreModelKit
import Foundation
import SwiftUI

struct WriterModelQuickSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var viewModel = WriterModelSheetViewModel()
    @ScaledMetric(relativeTo: .body) private var hitTarget: CGFloat = Theme.Layout.hitTarget

    private var configuredProviders: [ProviderSetting] {
        viewModel.configuredProviders(in: store)
    }

    private var activeProvider: ProviderSetting? {
        viewModel.activeProvider(in: store)
    }

    var body: some View {
        @Bindable var viewModel = viewModel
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
                    await viewModel.resetAndPrefetch(in: store)
                }
                .onDisappear {
                    viewModel.cancelTasks()
                }
                .sheet(isPresented: $viewModel.showingModelPicker) {
                    modelPickerSheet
                }
                .alert("操作失败", isPresented: errorAlertBinding) {
                    Button("好", role: .cancel) { viewModel.errorMessage = nil }
                } message: {
                    Text(viewModel.errorMessage ?? "")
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
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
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
        let capability = viewModel.thinkingCapability(for: provider, in: store)
        return Section {
            ModelQuickPickerRow(
                modelTitle: provider.resolvedModel.isEmpty ? provider.kind.displayName : provider.resolvedModel,
                isFetching: viewModel.isFetchingModels,
                hitTarget: hitTarget
            ) {
                viewModel.fetchModels(for: provider, in: store)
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
            models: viewModel.models,
            currentModel: activeProvider?.resolvedModel ?? ""
        ) { picked in
            viewModel.applyModel(picked, providerID: providerID, in: store)
        }
    }

    private func thinkingBinding(for providerID: String) -> Binding<ThinkingLevel> {
        let cache = store.credentials.environment.thinkingCache
        return Binding(
            get: {
                store.settings.providers.first { $0.id == providerID }?.effectiveThinkingLevel(cache: cache) ?? .off
            },
            set: { level in
                store.updateProvider(id: providerID) { provider in
                    provider.thinkingLevel = provider.thinkingCapability(cache: cache).normalize(level)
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
