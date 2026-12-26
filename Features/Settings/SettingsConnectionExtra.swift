// Trama 连接与模型页的专属分区：任务模型 → 世界更新模型。

import CoreLLMKit
import SwiftUI

struct SettingsConnectionExtraSection: View {
    let store: AppStore

    var body: some View {
        taskModelSection
    }

    private var taskModelSection: some View {
        Section {
            NavigationLink {
                SyncProviderPicker(store: store)
            } label: {
                SettingsLabelRow(
                    title: "世界更新模型",
                    detail: narrativeSyncModelShortLabel
                )
            }
        } header: {
            AppSectionHeader(title: "任务模型")
        }
    }

    private var narrativeSyncModelShortLabel: String {
        providerShortLabel(for: store.settings.narrativeSyncProviderID)
    }

    private func providerShortLabel(for providerID: String) -> String {
        guard !providerID.isEmpty,
              let provider = store.settings.providers.first(where: { $0.id == providerID })
        else { return "跟随当前" }
        return provider.resolvedModel.isEmpty ? provider.kind.displayName : provider.resolvedModel
    }
}

/// 后台世界更新与档案提取的独立模型选择器。
struct SyncProviderPicker: View {
    let store: AppStore

    var body: some View {
        TaskProviderPicker(
            store: store,
            navigationTitle: "世界更新模型",
            selectedProviderID: store.settings.narrativeSyncProviderID,
            footerText: "可选轻量快速的非思考模型，负责后台更新世界与提取档案。选「跟随当前」时复用主模型并关闭思考。"
        ) { providerID in
            store.updateSettings { $0.narrativeSyncProviderID = providerID }
        }
    }
}

private struct TaskProviderPicker: View {
    let store: AppStore
    let navigationTitle: String
    let selectedProviderID: String
    var footerText: String? = nil
    let onSelect: @MainActor (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorialPalette) private var palette

    var body: some View {
        List {
            Section {
                row(
                    title: "跟随当前 AI 服务商",
                    selected: selectedProviderID.isEmpty
                ) {
                    select("")
                }
            } footer: {
                if let footerText {
                    Text(footerText)
                        .font(Theme.metadata)
                }
            }

            Section {
                ForEach(store.settings.providers) { provider in
                    providerOptionRow(provider)
                }
            } header: {
                AppSectionHeader(title: "指定AI服务商")
            }
        }
        .listStyle(.insetGrouped)
        .settingsFormColumn()
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func providerOptionRow(_ provider: ProviderSetting) -> some View {
        row(
            kind: provider.kind,
            baseURL: provider.baseURL,
            preset: provider.resolvedPreset,
            title: provider.model.isEmpty
                ? provider.displayTitle
                : "\(provider.displayTitle)（\(provider.model)）",
            selected: selectedProviderID == provider.id
        ) {
            select(provider.id)
        }
    }

    private func row(
        kind: ProviderKind? = nil,
        baseURL: String? = nil,
        preset: OpenAICompatiblePreset? = nil,
        title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.m) {
                if let kind {
                    ProviderIcon(kind: kind, baseURL: baseURL, preset: preset)
                }
                Text(title)
                    .font(Theme.label)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: Theme.Spacing.s)

                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .accessibilityLabel("当前")
                }
            }
            .contentShape(Rectangle())
            .frame(minHeight: Theme.Layout.rowContentHeight)
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func select(_ providerID: String) {
        onSelect(providerID)
        dismiss()
    }
}
