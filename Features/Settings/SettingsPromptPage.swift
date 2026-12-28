// 设置二级页「提示词与资料」。
//
// 承载全局写作基准与写作行为开关。

import CoreContextKit
import CoreModelKit
import CoreNarrativeKit
import SwiftUI
import UIKit

struct SettingsPromptPage: View {
    let store: AppStore

    var body: some View {
        Form {
            promptIntegrationSection
            writingBehaviorSection
        }
        .settingsFormColumn()
        .navigationTitle("提示词与资料")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 分组

    private var promptIntegrationSection: some View {
        Section {
            NavigationLink {
                PromptManagerPane(store: store) {
                    PromptComposer.tierZeroBlocks(
                        globalPreset: store.settings.globalPreset,
                        skills: store.settings.skills,
                        aiFlavorRules: store.settings.aiFlavorRules
                    )
                }
            } label: {
                SettingsLabelRow(
                    title: "全局预设与技能",
                    detail: "\(store.settings.skills.count) 个技能"
                )
            }

            NavigationLink {
                CorpusPane(store: store) { entry in
                    // 设置页为配置管理入口，取用操作将原句直接写入剪贴板。
                    UIPasteboard.general.string = entry.text
                    store.feedback.toast = "已复制原句"
                }
            } label: {
                SettingsLabelRow(
                    title: "语料收集库",
                    detail: "\(store.settings.corpusLibraries.count) 个库"
                )
            }
        } header: {
            AppSectionHeader(title: "全局写作基准")
        }
    }

    private var writingBehaviorSection: some View {
        Section {
            Toggle("启用语料收集库", isOn: settingsBinding(store, \.corpusEnabled))
            Toggle("默认流式输出", isOn: settingsBinding(store, \.streamByDefault))
            Toggle("采纳正文后自动更新世界与伏笔", isOn: settingsBinding(store, \.sleepTimeStateSync))
            Toggle("换场时自动收起前场上下文", isOn: settingsBinding(store, \.autoSceneContextPruning))
            Toggle("写作时允许模型主动查前文（实验）", isOn: settingsBinding(store, \.enableWriterReadOnlyTools))
            Toggle("尾部锚定全局预设", isOn: settingsBinding(store, \.reinforceStyleAtTail))
            Picker("历史思维链回灌", selection: settingsBinding(store, \.reasoningContextPolicy)) {
                ForEach(ReasoningContextPolicy.allCases) { policy in
                    Text(policy.displayName).tag(policy)
                }
            }
            .pickerStyle(.menu)
        } header: {
            AppSectionHeader(title: "写作行为")
        }
    }

}
