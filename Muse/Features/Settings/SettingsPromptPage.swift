// 设置二级页「提示词与召回」：全局写作基准与召回行为开关。

import CoreContextKit
import CoreModelKit
import CoreRecallKit
import SwiftUI

struct SettingsPromptPage: View {
    let store: AppStore

    var body: some View {
        Form {
            promptIntegrationSection
            recallBehaviorSection
        }
        .settingsFormColumn()
        .navigationTitle("提示词与召回")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var promptIntegrationSection: some View {
        Section {
            NavigationLink {
                PromptManagerPane(store: store) {
                    MusePromptComposer.tierZeroBlocks(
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
        } header: {
            AppSectionHeader(title: "全局写作基准")
        }
    }

    private var recallBehaviorSection: some View {
        Section {
            Toggle("默认流式输出", isOn: settingsBinding(store, \.streamByDefault))
            Toggle("尾部锚定全局预设", isOn: settingsBinding(store, \.reinforceStyleAtTail))
            Toggle("允许模型主动读前文", isOn: settingsBinding(store, \.enableRecallTools))
            Picker("历史思维链回灌", selection: settingsBinding(store, \.reasoningContextPolicy)) {
                ForEach(ReasoningContextPolicy.allCases) { policy in
                    Text(policy.displayName).tag(policy)
                }
            }
            .pickerStyle(.menu)
        } header: {
            AppSectionHeader(title: "召回与写作行为")
        } footer: {
            Text("开启后，支持工具调用的流式模型会按需查阅前文；关闭或不支持时自动按段落召回。")
                .font(Theme.metadata)
        }
    }
}
