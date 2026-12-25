// 阅读页搜索面板：提供关键词输入、匹配结果列表及上下导航。

import Foundation
import SwiftUI

/// 搜索面板：检索当前正文内容。
///
/// 面板以覆盖层形式展示于正文上方，不改变正文布局。检索进行中展示加载态，
/// 结果就绪或确认为空后再切换内容，避免界面闪烁。
struct ReaderSearchPanel: View {
    @Binding var query: String
    let matches: [ReaderMatch]
    let currentIndex: Int
    /// 全文检索进行中状态；为 true 时显示加载提示。
    let isSearching: Bool
    let onSubmit: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onSelect: (Int) -> Void
    let onClose: () -> Void

    /// 结果列表最多展示的行数；其余命中仍可通过上一处 / 下一处导航。
    private static let visibleRows = 60

    @Environment(\.editorialPalette) private var palette
    @FocusState private var focused: Bool
    /// 列表高度随 Dynamic Type 缩放，避免大字号下可视区域过小。
    @ScaledMetric(relativeTo: .body) private var resultListHeight: CGFloat = 160

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            searchField
            if !trimmedQuery.isEmpty {
                results
            }
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.s)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider().overlay(Theme.separator)
        }
        .onAppear { focused = true }
    }

    // MARK: - 输入

    private var searchField: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .font(Font.footnote)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            TextField("搜索正文", text: $query)
                .font(Font.subheadline)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .accessibilityLabel("搜索正文")
                .onSubmit(onSubmit)

            if !query.isEmpty {
                clearButton
            }

            Button {
                focused = false
                onClose()
            } label: {
                Text("收起")
                    .font(Font.footnote.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .frame(minHeight: Theme.Layout.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.Spacing.m)
        .padding(.vertical, Theme.Spacing.xs)
        .background(Theme.field)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous))
    }

    private var clearButton: some View {
        Button {
            query = ""
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(Font.footnote)
                .foregroundStyle(.tertiary)
                .frame(
                    minWidth: Theme.Layout.hitTarget,
                    minHeight: Theme.Layout.hitTarget
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("清空关键词")
    }

    // MARK: - 状态与命中

    @ViewBuilder
    private var results: some View {
        if isSearching {
            AppStatusLine(kind: .progress, text: "正在搜索…")
        } else if matches.isEmpty {
            InlineEmptyState(
                symbol: "magnifyingglass",
                message: "没有找到「\(trimmedQuery)」"
            )
        } else {
            statusRow
            resultList
        }
    }

    private var statusRow: some View {
        HStack(spacing: Theme.Spacing.m) {
            Text(statusText)
                .font(Font.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 0)

            Button(action: onPrevious) {
                Label("上一处", systemImage: "chevron.up")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("上一处")

            Button(action: onNext) {
                Label("下一处", systemImage: "chevron.down")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("下一处")
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var statusText: String {
        "第 \(currentIndex + 1)/\(matches.count) 处命中"
    }

    // MARK: - 命中列表

    private var resultList: some View {
        let visible = Array(matches.prefix(Self.visibleRows).enumerated())
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(visible, id: \.element.id) { index, match in
                    resultRowWithDivider(index: index, match: match)
                }
                if matches.count > Self.visibleRows {
                    overflowFooter
                }
            }
        }
        .frame(maxHeight: resultListHeight)
        .scrollDismissesKeyboard(.immediately)
        .cardSurface(radius: Theme.Radius.medium)
    }

    private var overflowFooter: some View {
        Text("还有 \(matches.count - Self.visibleRows) 条")
            .font(Font.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.m)
            .padding(.vertical, Theme.Spacing.s)
    }

    private func resultRowWithDivider(index: Int, match: ReaderMatch) -> some View {
        VStack(spacing: 0) {
            resultRow(index: index, match: match)
            Divider().overlay(Theme.separator)
        }
    }

    private func resultRow(index: Int, match: ReaderMatch) -> some View {
        Button {
            onSelect(index)
        } label: {
            HStack(alignment: .top, spacing: Theme.Spacing.s) {
                Text("\(index + 1)")
                    .font(Theme.numeric)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, Theme.Spacing.xs)
                Text(match.snippet)
                    .font(Theme.prose)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.m)
            .padding(.vertical, Theme.Spacing.s)
            .background(index == currentIndex ? palette.accentSoft : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
