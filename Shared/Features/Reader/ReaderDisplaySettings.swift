// 阅读显示设置：字号、行距与实时预览。

import Foundation
import SwiftUI

struct DisplaySettingsSheet: View {
    @Binding var fontSize: Double
    @Binding var lineHeight: Double

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    @State private var confirmingReset = false

    private static let previewLine = "夜色像被谁拧暗了一格，走廊尽头的灯还亮着。"

    /// 预览按与阅读页相同的方式跟随 Dynamic Type。
    private var previewFontSize: CGFloat {
        DynamicTypeFont.bodySize(fontSize, dynamicTypeSize: dynamicTypeSize)
    }

    var body: some View {
        NavigationStack {
            formContent
                .navigationTitle("阅读显示设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
                .alert("恢复默认？", isPresented: $confirmingReset) {
                    resetAlertActions
                }
        }
    }

    private var formContent: some View {
        Form {
            DisplaySliderSection(
                title: "字号",
                valueText: "\(Int(fontSize)) pt",
                value: $fontSize,
                range: 13...28,
                step: 1,
                leadingSymbol: "textformat.size.smaller",
                leadingFont: .footnote,
                trailingSymbol: "textformat.size.larger",
                trailingFont: .title3
            )

            DisplaySliderSection(
                title: "行距",
                valueText: String(format: "%.1f", lineHeight),
                value: $lineHeight,
                range: 1.2...2.0,
                step: 0.1,
                leadingSymbol: "text.alignleft",
                leadingFont: .caption,
                trailingSymbol: "arrow.up.and.down.text.horizontal",
                trailingFont: .footnote
            )

            previewSection
            resetSection
        }
    }

    private var previewSection: some View {
        Section {
            previewBlock
        } header: {
            AppSectionHeader(title: "预览")
        }
    }

    private var resetSection: some View {
        Section {
            Button("恢复默认", action: confirmReset)
        }
    }

    private func confirmReset() {
        confirmingReset = true
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            SheetConfirmButton { dismiss() }
        }
    }

    @ViewBuilder
    private var resetAlertActions: some View {
        Button("恢复默认", role: .destructive) { restoreDefaults() }
        Button("取消", role: .cancel) {}
    }

    private var previewBlock: some View {
        Text(Self.previewLine)
            .font(ReaderStyle.bodyFont(size: previewFontSize))
            .foregroundStyle(ReaderStyle.ink(for: palette))
            .lineSpacing(ReaderStyle.lineSpacing(size: previewFontSize, lineHeight: lineHeight))
            .frame(maxWidth: .infinity, alignment: .leading)
            .themeAnimation(Theme.motionSelection, value: fontSize)
            .themeAnimation(Theme.motionSelection, value: lineHeight)
            .padding(.vertical, Theme.Spacing.xs)
    }

    private func restoreDefaults() {
        fontSize = 17
        lineHeight = WriterTypography.lineHeight
    }
}

private struct DisplaySliderSection: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let leadingSymbol: String
    let leadingFont: Font
    let trailingSymbol: String
    let trailingFont: Font

    var body: some View {
        Section {
            sliderContent
        }
    }

    private var sliderContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            headerRow
            IconSliderRow(
                value: $value,
                range: range,
                step: step,
                leadingSymbol: leadingSymbol,
                leadingFont: leadingFont,
                trailingSymbol: trailingSymbol,
                trailingFont: trailingFont
            )
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private var headerRow: some View {
        HStack {
            Text(title)
                .font(Theme.label)
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Text(valueText)
                .font(Theme.numeric)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
    }
}

private struct IconSliderRow: View {
    @Environment(AppStore.self) private var store
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let leadingSymbol: String
    let leadingFont: Font
    let trailingSymbol: String
    let trailingFont: Font

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            Image(systemName: leadingSymbol)
                .font(leadingFont)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            TactileSlider(
                value: $value,
                in: range,
                step: step,
                hapticsEnabled: store.settings.hapticsEnabled
            )
            Image(systemName: trailingSymbol)
                .font(trailingFont)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }
}
