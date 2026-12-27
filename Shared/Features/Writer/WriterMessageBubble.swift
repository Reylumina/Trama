// 对话气泡：用户/助手/系统三种样式与版本切换。
// 以及流式生成中的气泡（只订阅控制器里的实时文本）。

import CoreModelKit
import SwiftUI
import UIKit

struct WriterMessageActions {
    var selectVariant: (Int) -> Void = { _ in }
    var toggleSelection: () -> Void = {}
}

/// 一条已完成的助手或用户消息。版本切换条只在有多版本时出现。
struct WriterMessageBubble: View {
    let message: ChatMessage
    /// 生成中传 true，避免并发修改同一份对话。
    let isBusy: Bool
    /// 多选态：整条气泡可点选。
    let isSelecting: Bool
    let isSelected: Bool
    /// 标记上次生成是否被系统中断。
    var isInterrupted = false
    /// 正文栏宽度上限（字号 × 36）。超出时居中。
    var bodyMaxWidth: CGFloat = .infinity
    /// 用户气泡的宽度上限 = 对话列宽的 80%。nil 表示列宽还没量到。
    var userBubbleMaxWidth: CGFloat?
    /// 由外层列表维护思考过程展开态。
    var isReasoningExpanded: Bool = false
    var onToggleReasoning: () -> Void = {}
    /// 非多选态下的长按菜单构建闭包（仅挂载在非交互正文区，避免拦截思考折叠与版本切换点击）。
    var contextMenu: (@MainActor () -> [ContextMenuSection])? = nil
    let actions: WriterMessageActions

    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    /// 阅读页调过的行距，创作页跟着用同一个值。
    @AppStorage(ReaderStorageKey.lineHeight) private var lineHeight: Double = WriterTypography.lineHeight

    /// 与流式视图、正文编辑器同一套字号。
    private var bodyFontSize: CGFloat {
        WriterTypography.fontSize(store.settings.bodyFontSize, dynamicTypeSize: dynamicTypeSize)
    }

    /// 与流式气泡共用同一套行距，生成结束换气泡不会变高。
    private var bodyLineSpacing: CGFloat {
        WriterTypography.lineSpacing(size: bodyFontSize, lineHeight: lineHeight)
    }

    var body: some View {
        Group {
            switch message.role {
            case .system:
                systemRow
            case .user:
                userRow
            case .assistant:
                assistantRow
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting { actions.toggleSelection() }
        }
        // 长按交互由外层 contextMenu 统一承载。
        .overlay(alignment: .topLeading) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(Font.title3)
                    .foregroundStyle(isSelected ? palette.accent : Color.secondary)
                    .padding(Theme.Spacing.xs)
                    // 浮在内容上的选中标记也走统一玻璃入口，不在页面里直接铺材质。
                    .glassSurface(Circle())
                    .offset(x: -2, y: -2)
            }
        }
    }

    // MARK: - 三种样式

    /// 系统行：一次性状态，只占一行，最常见的弱层级。
    private var systemRow: some View {
        Text(message.content)
            .font(Font.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// 用户气泡：实底与反色文字。收发关系由实底/无底表达，
    /// 和系统「信息」一致；不加描边、不加投影，宽度不超过列宽 80%，文本采用两端对齐。
    private var userRow: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: Theme.Spacing.xxl)
            VStack(alignment: .trailing, spacing: Theme.Spacing.xs) {
                JustifiedText(
                    attributed: WriterTypography.attributedDocument(
                        message.content,
                        fontSize: bodyFontSize,
                        lineHeight: lineHeight,
                        alignsLastLine: true,
                        foregroundColor: palette.inkUIColor
                    ),
                    lineSpacing: bodyLineSpacing,
                    paragraphSpacing: WriterTypography.paragraphSpacing(
                        size: bodyFontSize,
                        lineHeight: lineHeight
                    ),
                    preservesParagraphStyles: true,
                    shrinksToFitWidth: true
                )
                .padding(.horizontal, Theme.Spacing.m)
                .padding(.vertical, Theme.Spacing.s)
                .background(
                    palette.bubble,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous)
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .opacity(message.contextMode == .excluded ? 0.55 : 1)

                if message.contextMode != .normal {
                    contextStatusTag
                }
            }
            .frame(maxWidth: userBubbleMaxWidth, alignment: .trailing)
            .writerContextMenu(enabled: !isSelecting, sections: contextMenu)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var assistantRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            header
                .writerContextMenu(enabled: !isSelecting, sections: contextMenu)
            if message.contextMode == .summaryOnly,
               !message.prunedSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("发给模型的摘要：\(message.prunedSummary)")
                    .font(Theme.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if let reasoning = message.reasoning, !reasoning.isEmpty {
                CompletedReasoningBlock(
                    reasoning: reasoning,
                    expanded: isReasoningExpanded,
                    onToggle: onToggleReasoning,
                    fontSize: max(12, bodyFontSize * 0.82),
                    lineHeight: lineHeight
                )
            }
            content
                .opacity(message.contextMode == .normal ? 1 : (message.contextMode == .summaryOnly ? 0.72 : 0.55))
                .writerContextMenu(enabled: !isSelecting, sections: contextMenu)
            if message.hasBranches, !isSelecting {
                versionSwitcher
                    .padding(.top, Theme.Spacing.xs)
            }
        }
        // 助手回复不铺底色，正文即气泡。
        .frame(maxWidth: bodyMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xs)
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.s) {
            WriterAssistantBadge()
            if let model = message.model, !model.isEmpty {
                Text(model)
                    .font(Theme.numeric)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            if isInterrupted {
                Text("已中断")
                    .font(Theme.badge)
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, Theme.Spacing.s)
                    .padding(.vertical, Theme.Spacing.xs)
                    .background(Capsule().fill(palette.accentSoft))
            }
            if message.contextMode != .normal {
                contextStatusTag
            }
            Spacer(minLength: 0)
            if message.hasBranches {
                Text("\(message.selectedVariant + 1)/\(message.variants.count)")
                    .font(Theme.numericSmall)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private var contextStatusTag: some View {
        switch message.contextMode {
        case .normal:
            EmptyView()
        case .summaryOnly:
            StatusPill(text: "仅发摘要", tone: .accent)
        case .excluded:
            StatusPill(text: "不发给模型", tone: .neutral)
        }
    }

    /// 已完成的回复：整条合并进单个 `JustifiedText`，以 `\n` 分段才能让 TextKit 的 `paragraphSpacing` 生效。
    private var content: some View {
        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return Group {
            if trimmed.isEmpty {
                Text("（空回复）")
                    .dynamicBodyFont(store.settings.bodyFontSize)
                    .foregroundStyle(.tertiary)
            } else {
                WriterAssistantBodyView(
                    text: message.content,
                    fontSize: bodyFontSize,
                    lineHeight: lineHeight,
                    palette: palette
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// `‹ 2/3 ›`：同一条回复的候选版本，切换只改 selectedVariant，不新增消息。
    private var versionSwitcher: some View {
        HStack(spacing: Theme.Spacing.s) {
            Button {
                actions.selectVariant(message.selectedVariant - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(Font.caption.weight(.semibold))
                    .frame(width: Theme.Layout.hitTarget, height: Theme.Layout.hitTarget)
            }
            .buttonStyle(.plain)
            .disabled(message.selectedVariant <= 0)
            .accessibilityLabel("上一版本")

            Text("\(message.selectedVariant + 1)/\(message.variants.count) 版本")
                .font(Theme.numericSmall)
                .foregroundStyle(.secondary)

            Button {
                actions.selectVariant(message.selectedVariant + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(Font.caption.weight(.semibold))
                    .frame(width: Theme.Layout.hitTarget, height: Theme.Layout.hitTarget)
            }
            .buttonStyle(.plain)
            .disabled(message.selectedVariant >= message.variants.count - 1)
            .accessibilityLabel("下一版本")

            Spacer(minLength: 0)
        }
    }
}

/// 完成态助手正文：单视图渲染整条回复，`Equatable` 避免外层滚动状态变化时重复排版。
private struct WriterAssistantBodyView: View, Equatable {
    let text: String
    let fontSize: CGFloat
    let lineHeight: Double
    let palette: EditorialPalette

    var body: some View {
        let lineSpacing = WriterTypography.lineSpacing(size: fontSize, lineHeight: lineHeight)
        JustifiedText(
            attributed: WriterTypography.attributedDocument(
                text,
                fontSize: fontSize,
                lineHeight: lineHeight,
                alignsLastLine: true,
                foregroundColor: palette.inkUIColor
            ),
            lineSpacing: lineSpacing,
            paragraphSpacing: WriterTypography.paragraphSpacing(size: fontSize, lineHeight: lineHeight),
            preservesParagraphStyles: true
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 助手身份标记：圆形符号与名字，完成与流式气泡共用。
struct WriterAssistantBadge: View {
    @Environment(\.editorialPalette) private var palette
    /// 圆标直径跟随字号缩放，图标尺寸由所在文字决定。
    @ScaledMetric(relativeTo: .caption) private var markDiameter: CGFloat = 18

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "sparkles")
                .font(Theme.badge)
                // 强调色圆底上的图标用 onAccent（三套主题深浅态均满足 WCAG AA >= 4.5:1）。
                .foregroundStyle(Theme.onAccent)
                .frame(width: markDiameter, height: markDiameter)
                .background(palette.accent, in: Circle())
            Text(AppRuntimeIdentity.writerDisplayName)
                .font(Font.caption.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AppRuntimeIdentity.writerDisplayName)
    }
}

/// 流式生成中的气泡，只订阅控制器里的实时文本。
///
/// 文本按 `displayInterval`（默认约 33ms，低电量或过热时降频）合帧后写进 `streamingText`；这里只渲染
/// 控制器给的当前值，不自己定时，也不逐 token 触发外层列表重算。
struct WriterStreamingBubble: View {
    let controller: WriterController
    /// 正文栏宽度上限。与完成态气泡同一宽度，换气泡时不重新折行。
    var bodyMaxWidth: CGFloat = .infinity

    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    /// 阅读页调过的行距，流式气泡跟着用同一个值。
    @AppStorage(ReaderStorageKey.lineHeight) private var lineHeight: Double = WriterTypography.lineHeight
    @State private var reasoningExpanded = false

    private var bodyFontSize: CGFloat {
        WriterTypography.fontSize(store.settings.bodyFontSize, dynamicTypeSize: dynamicTypeSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            header
            content
        }
        .frame(maxWidth: bodyMaxWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xs)
    }

    /// 生成中的状态行：仅显示「创作中与字数」（停止入口在输入条主操作键）。
    private var header: some View {
        HStack(spacing: Theme.Spacing.s) {
            WriterAssistantBadge()
            Text("创作中")
                .font(Font.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text("\(controller.streamingCharacterCount.formatted()) 字")
                .font(Theme.numericSmall)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .contentTransition(.numericText())
        }
    }

    @ViewBuilder
    private var content: some View {
        // 思考过程独立成子视图并默认折叠：折叠态只观察字数，不订阅长字符串以消除卡顿。
        if controller.streamingReasoningCharacterCount > 0 {
            StreamingReasoningBlock(
                controller: controller,
                expanded: $reasoningExpanded,
                fontSize: max(12, bodyFontSize * 0.82),
                lineHeight: lineHeight
            )
        }

        if controller.streamingText.isEmpty {
            // 首帧就有内容：占位也算一行正文，气泡不会是零高度。
            Text("……")
                .font(Theme.reply)
                .foregroundStyle(.tertiary)
        } else {
            // 生成中用 UITextView 增量排版；字号/行距/宽度与完成态气泡同一套换算。
            StreamingTextView(
                text: controller.streamingText,
                characterCount: controller.streamingCharacterCount,
                fontSize: bodyFontSize,
                lineHeight: lineHeight,
                lineSpacing: WriterTypography.lineSpacing(size: bodyFontSize, lineHeight: lineHeight),
                foregroundColor: palette.inkUIColor
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 完成态气泡的思考过程折叠区：默认折叠，展开态由外层维护以驱动容器即时重排。
private struct CompletedReasoningBlock: View {
    let reasoning: String
    let expanded: Bool
    let onToggle: () -> Void
    let fontSize: CGFloat
    let lineHeight: Double

    var body: some View {
        let lineSpacing = WriterTypography.lineSpacing(size: fontSize, lineHeight: lineHeight)
        ReasoningDisclosure(
            characterCount: reasoning.count,
            expanded: expanded,
            onToggle: onToggle
        ) {
            JustifiedText(
                attributed: WriterTypography.attributedDocument(
                    reasoning,
                    fontSize: fontSize,
                    lineHeight: lineHeight,
                    alignsLastLine: true,
                    foregroundColor: .secondaryLabel
                ),
                lineSpacing: lineSpacing,
                paragraphSpacing: WriterTypography.paragraphSpacing(size: fontSize, lineHeight: lineHeight),
                preservesParagraphStyles: true
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 流式思考过程独立子视图：默认折叠时只读字数。
private struct StreamingReasoningBlock: View {
    let controller: WriterController
    @Binding var expanded: Bool
    let fontSize: CGFloat
    let lineHeight: Double

    var body: some View {
        ReasoningDisclosure(
            characterCount: controller.streamingReasoningCharacterCount,
            expanded: expanded,
            onToggle: { expanded.toggle() }
        ) {
            if let reasoning = controller.streamingReasoning, !reasoning.isEmpty {
                // 流式长思维链放入限高独立滚动区，避免持续撑高外层对话 VStack 导致整屏掉帧。
                ScrollView {
                    Text(reasoning)
                        .font(ReaderStyle.bodyFont(size: fontSize))
                        .lineSpacing(WriterTypography.lineSpacing(size: fontSize, lineHeight: lineHeight))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: 220)
            }
        }
    }
}

/// 思考过程折叠头部与展开容器（流式与完成态共用）。
private struct ReasoningDisclosure<Content: View>: View {
    let characterCount: Int
    let expanded: Bool
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Button(action: onToggle) {
                HStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace))
                    Text(expanded ? "收起思考过程" : "思考过程")
                        .font(Font.caption.weight(.semibold))
                    Text("（\(characterCount.formatted()) 字）")
                        .font(Theme.numericSmall)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: Theme.Layout.rowContentHeight * 0.72, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: expanded)
            .accessibilityLabel(expanded ? "收起思考过程" : "展开思考过程")

            if expanded {
                content()
                    .padding(Theme.Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous)
                    )
            }
        }
        .padding(.bottom, expanded ? Theme.Spacing.xs : 0)
    }
}

/// 系统剪贴板操作封装。
enum WriterClipboard {
    static func copy(_ text: String) {
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
    }
}
