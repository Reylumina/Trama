// 设置首页：分类导航入口，具体功能收拢至二级子页面。
//
// 首页展示六个设置分类及状态摘要；缺少 API Key 时首行动态展示配置提醒。

import SwiftUI
import CoreLLMKit

/// 设置二级分类。用值驱动导航，CI 截图可以通过启动参数直接落到某一页。
enum SettingsCategory: String, Hashable, CaseIterable {
    case connection
    case prompts
    case archive
    case storage
    case appearance
    case about
}

/// 供 CI 截图 / 深链使用的编辑入口：Provider 走 sheet，上下文预算进入三级页。
enum SettingsEditorRoute: String, Hashable {
    case provider = "provider"
    case contextBudget = "contextbudget"

    var category: SettingsCategory {
        .connection
    }
}

struct SettingsView: View {
    private let store: AppStore

    /// 启动参数 `-settingsPage connection` 直接落到二级页；`-settingsEditor`
    /// 再进入编辑入口（sheet 或三级页）。两者都只给截图流水线用，正常启动没有。
    @State private var path = NavigationPath()
    @State private var previewProvider: ProviderSetting?

    init(store: AppStore) {
        self.store = store
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    NavigationLink(value: SettingsCategory.connection) {
                        connectionRow
                    }
                    categoryLink(
                        .prompts,
                        title: AppRuntimeIdentity.promptSettingsRowTitle,
                        symbol: "text.book.closed",
                        tint: .purple,
                        detail: "\(store.settings.skills.count) 个技能"
                    )
                    categoryLink(
                        .archive,
                        title: "存档与备份",
                        symbol: "externaldrive",
                        tint: .indigo,
                        detail: "\(store.projects.count) 本"
                    )
                    categoryLink(
                        .storage,
                        title: "存储与用量",
                        symbol: "chart.bar",
                        tint: .orange
                    )
                    categoryLink(
                        .appearance,
                        title: "外观与交互",
                        symbol: "paintbrush",
                        tint: .pink,
                        detail: store.settings.theme.displayName
                    )
                    categoryLink(
                        .about,
                        title: "关于",
                        symbol: "info.circle",
                        tint: .green,
                        detail: Attribution.versionLine
                    )
                }
            }
            .listStyle(.insetGrouped)
            .settingsFormColumn()
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .preferredColorScheme(store.settings.theme.colorScheme)
            .navigationDestination(for: SettingsCategory.self) { category in
                destination(for: category)
            }
            .navigationDestination(for: SettingsEditorRoute.self) { route in
                editorDestination(for: route)
            }
            .sheet(item: $previewProvider) { provider in
                ProviderEditorView(store: store, provider: provider) {
                    previewProvider = nil
                }
            }
        }
        .onAppear {
            // 首次进入就带参数：把二级页或编辑入口推进去（只做一次）。
            guard path.isEmpty else { return }
            if let editor = SettingsView.launchEditor {
                path.append(editor.category)
                switch editor {
                case .provider:
                    previewProvider = store.settings.activeProvider
                        ?? store.settings.providers.first
                case .contextBudget:
                    path.append(editor)
                }
            } else if let launch = SettingsView.launchCategory {
                path.append(launch)
            }
        }
    }

    private func categoryLink(
        _ category: SettingsCategory,
        title: String,
        symbol: String,
        tint: Color,
        detail: String = ""
    ) -> some View {
        NavigationLink(value: category) {
            AppSettingsRow(
                title: title,
                symbol: symbol,
                symbolTint: tint,
                symbolFilled: true,
                detail: detail
            )
        }
    }

    private var connectionRow: some View {
        HStack(spacing: Theme.Spacing.m) {
            IconTile(
                symbol: hasKey ? "point.3.connected.trianglepath.dotted" : "key.fill",
                tint: .blue,
                filled: true
            )

            Text("连接与模型")
                .font(Theme.label)
                .foregroundStyle(.primary)

            Spacer(minLength: Theme.Spacing.s)

            if hasKey {
                Text(activeModelShort)
                    .font(Theme.label)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                StatusPill(text: "未配置", tone: .warning)
            }
        }
        .contentShape(Rectangle())
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }

    private var hasKey: Bool {
        store.credentials.hasAnyAPIKey(providers: store.settings.providers)
    }

    private var activeModelShort: String {
        guard let provider = store.settings.activeProvider else { return "未选择" }
        let model = provider.resolvedModel
        return model.isEmpty ? provider.kind.displayName : model
    }

    @ViewBuilder
    private func destination(for category: SettingsCategory) -> some View {
        switch category {
        case .connection:
            SettingsConnectionPage(store: store)
        case .prompts:
            SettingsPromptPage(store: store)
        case .archive:
            SettingsArchivePage(store: store)
        case .storage:
            SettingsStoragePage(store: store)
        case .appearance:
            SettingsAppearancePage(store: store)
        case .about:
            SettingsAboutPage(store: store)
        }
    }

    @ViewBuilder
    private func editorDestination(for route: SettingsEditorRoute) -> some View {
        switch route {
        case .provider:
            // 正常入口通过 sheet 编辑；仅在直接导航到该路由时兜底回连接页。
            SettingsConnectionPage(store: store)
        case .contextBudget:
            ContextBudgetPage(store: store)
        }
    }

    private static var launchCategory: SettingsCategory? {
        LaunchArguments.settingsPage.flatMap(SettingsCategory.init(rawValue:))
    }

    private static var launchEditor: SettingsEditorRoute? {
        LaunchArguments.settingsEditor.flatMap {
            SettingsEditorRoute(rawValue: $0.lowercased())
        }
    }
}
