// 二/三/四级界面通用组件：仅补充系统默认样式缺失部分，不持有业务状态。

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CoreLLMKit

/// 通用纯文本导出文档（UTF-8 `.txt`），供阅读页与写作页面的 `.fileExporter` 复用。
struct PlainTextFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let decoded = String(data: data, encoding: .utf8)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = decoded
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

// MARK: - 页面底板

extension View {
    /// 分组表单页底：随当前纸感主题（浅色纸底 / 深色暗展墙）动态刷新，与内容页保持统一视觉基调。
    func groupedPageBackground() -> some View {
        modifier(PageBackgroundModifier())
    }
}

// MARK: - 行内控件

/// 行内搜索框：36pt 胶囊、放大镜与清除键。
///
/// 清除按钮与胶囊等高，不参与行高计算：若设为 44pt 会导致输入文字后整栏高度增加 8pt。
/// 焦点由组件自己持有，调用方不关心。
struct InlineSearchField: View {
    let placeholder: String
    @Binding var text: String

    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = Theme.Layout.controlHeight

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .font(Font.footnote)
                .foregroundStyle(.tertiary)

            TextField(placeholder, text: $text)
                .font(Font.subheadline)
                .textFieldStyle(.plain)
                .focused($focused)
                .submitLabel(.done)
                .onSubmit { focused = false }

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(Font.footnote)
                        .foregroundStyle(.tertiary)
                        // 点击热区 44pt，通过负内边距抵消外扩占位，避免搜索框高度增加。
                        .frame(
                            width: Theme.Layout.hitTarget,
                            height: Theme.Layout.hitTarget
                        )
                        .contentShape(Rectangle())
                        .padding(.vertical, -(Theme.Layout.hitTarget - size) / 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, Theme.Spacing.m)
        .frame(minHeight: size)
        .background(Theme.field)
        .clipShape(Capsule())
    }
}

// MARK: - 语义色

/// 状态色调。
enum AppTone {
    case neutral
    case accent
    case success
    case warning
    case danger

    var color: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return Theme.accent
        case .success: return .green
        case .warning: return .orange
        case .danger: return .red
        }
    }

    func resolvedColor(with palette: EditorialPalette) -> Color {
        self == .accent ? palette.accent : color
    }

    func resolvedPillText(with palette: EditorialPalette) -> Color {
        resolvedColor(with: palette).mix(with: .primary, by: 0.35)
    }
}

// MARK: - 图标

/// 设置行 / 分类入口左侧的图标印章。
///
/// 尺寸采用 `@ScaledMetric`（基准 28pt）：图标背景方块在辅助功能字号下同步缩放。
/// 圆角与字形比例对齐系统设置：22.6% 圆角、54% 字形比例、medium 字重。
struct IconTile: View {
    let symbol: String
    var tint: Color? = nil
    /// 显式尺寸（可选，用于特殊场合）。不传就按 28pt 基准跟随 Dynamic Type 缩放。
    var size: CGFloat? = nil
    /// 实底搭配白色符号（用于一级分类）；默认使用淡底与 tint 符号。
    var filled: Bool = false

    @Environment(\.editorialPalette) private var palette
    /// 基准 28pt、圆角 22.6%、字形 54%、medium：对齐系统设置规范度量。
    @ScaledMetric(relativeTo: .body) private var baseSize: CGFloat = Theme.Layout.iconTileSize

    private var effectiveSize: CGFloat { size ?? baseSize }
    private var resolvedTint: Color { tint ?? palette.accent }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: effectiveSize * 0.54, weight: .medium))
            .foregroundStyle(filled ? Color.white : resolvedTint)
            .frame(width: effectiveSize, height: effectiveSize)
            .background(
                filled ? resolvedTint : resolvedTint.opacity(Theme.tintedFillOpacity),
                in: RoundedRectangle(cornerRadius: effectiveSize * 0.226, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// AI 服务商图标：优先使用官方品牌资产图标，无资产时回退至 SF Symbol。
///
/// 品牌标不做 tinted symbol，保留官方颜色；底色用中性灰，避免品牌色和主题色
/// 互相染色。当前项由旁边的「当前」胶囊表示，不靠图标颜色。
struct ProviderIcon: View {
    let kind: ProviderKind
    var baseURL: String? = nil
    var preset: OpenAICompatiblePreset? = nil
    var tint: Color? = nil
    /// 显式尺寸（可选）。默认比 `IconTile` 大 4pt 容纳外框留白，使内部品牌标视觉尺寸与 28pt `IconTile` 一致。
    var size: CGFloat? = nil

    @Environment(\.editorialPalette) private var palette
    @ScaledMetric(relativeTo: .body) private var scaledSize: CGFloat = Theme.Layout.iconTileSize + 4

    private var resolvedSize: CGFloat { size ?? scaledSize }
    private var resolvedTint: Color { tint ?? palette.accent }
    private var resolvedAsset: String? {
        if kind == .openAICompatible, let preset, preset != .custom {
            return preset.logoAssetName
        }
        return kind.logoAssetName(forBaseURL: baseURL)
    }

    var body: some View {
        Group {
            if let asset = resolvedAsset {
                Image(asset)
                    .resizable()
                    .scaledToFit()
                    .padding(2)
            } else {
                Image(systemName: kind.symbolName)
                    .font(.system(size: resolvedSize * 0.54, weight: .medium))
                    .foregroundStyle(resolvedTint)
            }
        }
        .frame(width: resolvedSize, height: resolvedSize)
        .background(
            background,
            in: RoundedRectangle(cornerRadius: resolvedSize * 0.226, style: .continuous)
        )
        .accessibilityHidden(true)
    }

    private var background: Color {
        resolvedAsset == nil ? resolvedTint.opacity(0.12) : Color.primary.opacity(0.06)
    }
}

// MARK: - 区块标题

/// 带轻量符号切换与触感反馈的复制按钮：复制后短暂停留为对勾图标并自动复原。
struct CopyFeedbackButton: View {
    let title: String
    var copiedTitle: String = "已复制"
    let text: String
    var onCopy: (() -> Void)? = nil

    @State private var copied = false
    @State private var copyTick = 0

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
            copyTick &+= 1
            onCopy?()
        } label: {
            Label(
                copied ? copiedTitle : title,
                systemImage: copied ? "checkmark" : "doc.on.doc"
            )
            .font(Theme.labelSmall)
            .contentTransition(.symbolEffect(.replace))
        }
        .sensoryFeedback(.success, trigger: copyTick)
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .milliseconds(1_400))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// Form / List 的 Section header。
///
/// 中文无大小写之分，不启用 uppercase，以字重与颜色区分层级。
struct AppSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.sectionTitle)
            .foregroundStyle(.secondary)
            .textCase(nil)
    }
}

// MARK: - 行

/// 设置/索引页的统一导航行：图标与标题与右侧值。
///
/// 置于 `NavigationLink` 内时由系统添加箭头；单独使用时按需配置交互。
struct AppSettingsRow: View {
    let title: String
    var symbol: String? = nil
    var symbolTint: Color? = nil
    /// 一级分类用实底图标，与内容身份色一致。
    var symbolFilled: Bool = false
    var detail: String? = nil

    var body: some View {
        // 辅助功能字号下横向空间不足时切换为纵向排版：图标置顶，标题与数值各占一行。
        ViewThatFits(in: .horizontal) {
            horizontal
            vertical
        }
    }

    private var horizontal: some View {
        HStack(spacing: Theme.Spacing.m) {
            if let symbol {
                IconTile(symbol: symbol, tint: symbolTint, filled: symbolFilled)
            }
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
            Spacer(minLength: Theme.Spacing.s)
            detailText(lineLimit: 1)
        }
        .contentShape(Rectangle())
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }

    private var vertical: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.m) {
                if let symbol {
                    IconTile(symbol: symbol, tint: symbolTint, filled: symbolFilled)
                }
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
            }
            detailText(lineLimit: nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }

    @ViewBuilder
    private func detailText(lineLimit: Int?) -> some View {
        if let detail, !detail.isEmpty {
            Text(detail)
                .font(Theme.label)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(lineLimit)
        }
    }
}

/// 两端对齐的只读数值行。数字用等宽，避免刷新时抖动。
struct AppValueRow: View {
    let title: String
    let value: String
    var symbol: String? = nil
    var tone: AppTone = .neutral

    @Environment(\.editorialPalette) private var palette
    /// 图标列宽随字号缩放，与辅助功能字号下的文本列对齐。
    @ScaledMetric(relativeTo: .footnote) private var iconColumn: CGFloat = 20

    var body: some View {
        // 辅助功能字号下数值无法单行容纳时切换为纵向排版，避免数值异常折行断字。
        ViewThatFits(in: .horizontal) {
            horizontal
            vertical
        }
    }

    private var horizontal: some View {
        HStack(spacing: Theme.Spacing.s) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.footnote)
                    .foregroundStyle(tone.resolvedColor(with: palette))
                    .frame(width: iconColumn)
            }
            Text(title)
                .font(.body)
                .foregroundStyle(.primary)
            Spacer(minLength: Theme.Spacing.s)
            Text(value)
                .font(Theme.label)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }

    private var vertical: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.s) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.footnote)
                        .foregroundStyle(tone.resolvedColor(with: palette))
                        .frame(width: iconColumn)
                }
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
            }
            Text(value)
                .font(Theme.label)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: Theme.Layout.rowContentHeight)
    }
}

// MARK: - 状态

/// 胶囊状态：当前 / 已停用 / 未填 Key / 已保存。
struct StatusPill: View {
    let text: String
    var tone: AppTone = .neutral

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        Text(text)
            .font(Theme.badge)
            // 同色小字置于 16% 纯度背景时，浅色模式对比度仅约 2:1；向正文色阶调整后，
            // 深浅两档对比度均满足 4.5:1 标准，且保持色彩语义清晰。
            .foregroundStyle(tone.resolvedPillText(with: palette))
            .padding(.horizontal, Theme.Spacing.s)
            .padding(.vertical, 2)
            .background(Capsule().fill(tone.resolvedColor(with: palette).opacity(Theme.tintedFillOpacity)))
            .accessibilityLabel(text)
    }
}

/// 一行业务状态：加载中 / 成功 / 失败 / 普通说明。
///
/// 预留最小高度，避免空态与单行状态切换时布局抖动。
struct AppStatusLine: View {
    enum Kind {
        case info
        case progress
        case success
        case failure
    }

    let kind: Kind
    let text: String

    @ScaledMetric(relativeTo: .footnote) private var minHeight: CGFloat = 20

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.s) {
            switch kind {
            case .info:
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
            case .progress:
                ProgressView()
                    .controlSize(.small)
            case .success:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .failure:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(isFailure ? 3 : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: isFailure)
            Spacer(minLength: 0)
        }
        .frame(minHeight: minHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var isFailure: Bool {
        if case .failure = kind { return true }
        return false
    }
}

// MARK: - 字段

/// 输入框的共用外观：填充底与一级圆角与聚焦描边。
///
/// 内边距由调用方给：单行/多行字段是 m × s，长正文编辑器是 xs × xs（编辑器自带内边距）。
struct FieldChrome: ViewModifier {
    let focused: Bool
    var horizontal: CGFloat = Theme.Spacing.m
    var vertical: CGFloat = Theme.Spacing.s
    /// 表单行内的字段：不自己画圆角矩形。
    ///
    /// 卡片容器自带圆角，内部字段仅保留内边距与聚焦描边，避免嵌套圆角。
    var flat: Bool = false

    @Environment(\.editorialPalette) private var palette

    func body(content: Content) -> some View {
        let effectiveHorizontal = flat ? 0 : horizontal
        let effectiveVertical = flat ? Theme.Spacing.xs : vertical
        let padded = content
            .padding(.horizontal, effectiveHorizontal)
            .padding(.vertical, effectiveVertical)
        let strokeColor = focused ? palette.accent.opacity(0.45) : Color.clear

        Group {
            if flat {
                padded
                    .overlay(alignment: .bottom) {
                        if focused {
                            Rectangle()
                                .fill(palette.accent.opacity(0.6))
                                .frame(height: 1)
                        }
                    }
            } else {
                let shape = RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous)
                padded
                    .background(Theme.field)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(strokeColor, lineWidth: 1))
            }
        }
        .themeAnimation(Theme.motionSelection, value: focused)
    }
}
