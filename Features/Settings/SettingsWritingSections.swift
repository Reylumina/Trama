// 设置三级子页面：长上下文预算与外观交互配置。

import Foundation
import SwiftUI

// MARK: - 长上下文预算

/// 三级页：输入预算、单轮输出上限、由此算出的提示词预算。
///
/// 上下文窗口大小由模型定义，此处不支持手动调整。
struct ContextBudgetPage: View {
    let store: AppStore
    @State private var inputBudget = 0
    @State private var outputBudget = 0
    @State private var didEdit = false

    var body: some View {
        Form {
            if let provider = store.settings.activeProvider {
                Section {
                    AppValueRow(
                        title: "模型上下文窗",
                        value: settingsTokenText(effectiveWindow(for: provider.resolvedModel))
                    )
                }
            }

            Section {
                TokenSliderRow(
                    title: "输入预算",
                    values: Self.inputValues,
                    value: $inputBudget,
                    hapticsEnabled: store.settings.hapticsEnabled,
                    onCommit: {
                        didEdit = true
                        commitBudgets()
                    }
                )
            }

            Section {
                TokenSliderRow(
                    title: "单轮输出上限",
                    values: Self.outputValues,
                    value: $outputBudget,
                    hapticsEnabled: store.settings.hapticsEnabled,
                    onCommit: {
                        didEdit = true
                        commitBudgets()
                    }
                )
            }

            Section {
                AppValueRow(
                    title: "提示词预算",
                    value: settingsTokenText(store.settings.promptBudgetTokens)
                )
            }
        }
        .settingsFormColumn()
        .navigationTitle("长上下文预算")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            inputBudget = store.settings.inputBudgetTokens
            outputBudget = store.settings.reservedOutputTokens
        }
        .onDisappear { commitBudgets() }
    }

    /// 拖动结束或离开页面时提交一次，避免每个 tick 重写整份 settings.json。
    private func commitBudgets() {
        guard didEdit else { return }
        guard store.settings.inputBudgetTokens != inputBudget
            || store.settings.reservedOutputTokens != outputBudget else { return }
        store.updateSettings {
            $0.inputBudgetTokens = inputBudget
            $0.reservedOutputTokens = outputBudget
        }
    }

    private static let inputValues = [
        16_384, 32_768, 65_536, 131_072, 262_144, 524_288, 1_000_000,
    ]

    private static let outputValues = [
        8_192, 16_384, 24_576, 32_768, 49_152, 65_536, 100_000,
    ]

    private func effectiveWindow(for model: String) -> Int {
        store.settings.contextWindowTokens > 0
            ? store.settings.contextWindowTokens
            : TokenEstimator.contextWindow(for: model)
    }
}

// MARK: - 外观

/// 外观页的主题、正文字号与正文预览。
struct AppearanceSection: View {
    let store: AppStore

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    @State private var fontSize: Double

    init(store: AppStore) {
        self.store = store
        _fontSize = State(initialValue: min(28, max(13, store.settings.bodyFontSize)))
    }

    /// 预览要和正文页用同一套换算，否则设置页看着合适、正文却更大。
    private var previewFontSize: CGFloat {
        DynamicTypeFont.bodySize(fontSize, dynamicTypeSize: dynamicTypeSize)
    }

    var body: some View {
        Section {
            Picker("外观模式", selection: settingsBinding(store, \.theme)) {
                ForEach(AppTheme.allCases) { theme in
                    Text(theme.displayName).tag(theme)
                }
            }
            .pickerStyle(.menu)

            Picker("纸感主题", selection: settingsBinding(store, \.lightPaperTheme)) {
                ForEach(LightPaperTheme.allCases) { paper in
                    Text(paper.displayName).tag(paper)
                }
            }
            .pickerStyle(.menu)

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack {
                    Text("正文字号")
                    Spacer(minLength: 0)
                    Text("\(Int(fontSize)) pt")
                        .font(Theme.numeric)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                TactileSlider(
                    value: $fontSize,
                    in: 13...28,
                    step: 1,
                    hapticsEnabled: store.settings.hapticsEnabled,
                    onEditingChanged: { editing in
                        if !editing { commitFontSize() }
                    }
                )
            }
            .padding(.vertical, Theme.Spacing.xs)
        } header: {
            AppSectionHeader(title: "主题与正文")
        }

        Section {
            Text("夜色像被谁拧暗了一格，走廊尽头的灯还亮着。")
                .font(ReaderStyle.bodyFont(size: previewFontSize))
                .lineSpacing(ReaderStyle.lineSpacing(size: previewFontSize, lineHeight: WriterTypography.lineHeight))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Spacing.xs)
                .themeAnimation(Theme.motionSelection, value: fontSize)
                .themeAnimation(Theme.motionSelection, value: store.settings.lightPaperTheme)
                .accessibilityLabel("正文预览，\(Int(fontSize)) 点")
                .listRowBackground(palette.page)
        } header: {
            AppSectionHeader(title: "正文预览")
        }
        .onAppear {
            // 字号范围统一为阅读页的 13–28，避免两处静默截断。
            if store.settings.bodyFontSize != fontSize {
                commitFontSize()
            }
        }
        .onDisappear { commitFontSize() }
    }

    @MainActor
    private func commitFontSize() {
        guard store.settings.bodyFontSize != fontSize else { return }
        store.updateSettings { $0.bodyFontSize = fontSize }
        // 同步更新阅读页字号存储项，保持两处字号一致。
        UserDefaults.standard.set(fontSize, forKey: ReaderStorageKey.fontSize)
    }
}

/// 外观页的第二节：动画帧率。
struct SettingsAnimationSection: View {
    let store: AppStore

    var body: some View {
        Section {
            Toggle("限制界面动画为 60 帧", isOn: settingsBinding(store, \.limitAnimationFrameRate))
        } header: {
            AppSectionHeader(title: "动画")
        }
    }
}

/// 外观页的第三节：触感。
struct SettingsHapticsSection: View {
    let store: AppStore

    var body: some View {
        Section {
            Toggle("触感反馈", isOn: settingsBinding(store, \.hapticsEnabled))
        } header: {
            AppSectionHeader(title: "触感")
        }
    }
}

// MARK: - Token 滑块

/// 离散档位滑块，便于在大范围数值中快速调节。
struct TokenSliderRow: View {
    let title: String
    let values: [Int]
    @Binding var value: Int
    var hapticsEnabled: Bool = true
    /// 拖动结束时提交，调用方负责一次性写盘。
    var onCommit: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.s) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text(displayValue)
                    .font(Theme.numeric)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }

            TactileSlider(
                value: indexBinding,
                in: 0...Double(max(values.count - 1, 1)),
                step: 1,
                hapticsEnabled: hapticsEnabled,
                onEditingChanged: { editing in
                    if !editing { onCommit?() }
                }
            )
            .accessibilityLabel(title)
            .accessibilityValue(displayValue)

            HStack {
                Text(label(for: values.first ?? 0))
                    .font(Theme.badge)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(label(for: values.last ?? 0))
                    .font(Theme.badge)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private var selectedIndex: Int {
        values.enumerated().min {
            abs($0.element - value) < abs($1.element - value)
        }?.offset ?? 0
    }

    private var indexBinding: Binding<Double> {
        Binding(
            get: { Double(selectedIndex) },
            set: { raw in
                let index = min(max(Int(raw.rounded()), 0), values.count - 1)
                value = values[index]
            }
        )
    }

    private var displayValue: String {
        label(for: value)
    }

    private func label(for value: Int) -> String {
        if value == 0 { return "跟随模型" }
        if value >= 1_000_000, value % 1_000_000 == 0 {
            return "\(value / 1_000_000)M"
        }
        if value % 1_024 == 0 {
            return "\(value / 1_024)K"
        }
        if value >= 1_000, value % 1_000 == 0 {
            return "\(value / 1_000)K"
        }
        return value.formatted()
    }
}
