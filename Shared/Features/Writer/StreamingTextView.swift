import SwiftUI
import UIKit

/// 流式阶段只读正文视图：直接往 `UITextView.textStorage` 尾端追加，不重建全文属性串。
///
/// 采用 `UITextView` 与 `NSLayoutManager` 排版链路保障中文标点禁则与两端对齐渲染一致性，
/// 与 `JustifiedText` 共享排版属性与行距测量规则，避免生成完成切换视图组件时产生布局跳动。
struct StreamingTextView: UIViewRepresentable {
    let text: String
    /// 已接收的文本字符数。外部按合帧频率增量传入，避免视图更新时重复执行线性长度计算。
    let characterCount: Int
    let fontSize: CGFloat
    let lineHeight: Double
    let lineSpacing: CGFloat
    let foregroundColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        // 保持 TextKit 1 (`NSLayoutManager`) 以确保流式阶段增量 `textStorage.replaceCharacters`
        // 与中文标点禁则、两端对齐布局稳定无跳动。
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.isAccessibilityElement = true
        view.accessibilityTraits = .staticText
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        let signature = Self.signature(fontSize: fontSize, lineHeight: lineHeight, lineSpacing: lineSpacing)
        let colorChanged = coordinator.appliedForegroundColor != foregroundColor
        if coordinator.fontSignature != signature || colorChanged {
            coordinator.fontSignature = signature
            coordinator.appliedForegroundColor = foregroundColor
            coordinator.window = StreamingTextWindow()
            let rendered = coordinator.window.rendered(text, characterCount: characterCount).text
            applyFullReset(rendered, to: uiView, coordinator: coordinator)
            return
        }

        let sliced = coordinator.window.renderedSlice(text, characterCount: characterCount)
        let currentBaseOffset = coordinator.window.baseOffset
        let fullLength = sliced.sliceCount + (sliced.prefixed ? 2 : 0)

        // 快路径：仅当精确原始游标存在、窗口未重置且末尾切片无换行与首尾空白漂移时，才原地替换尾段。
        if !sliced.reset,
           let rawPrefixEnd = coordinator.completedRawPrefixEnd,
           coordinator.appliedBaseOffset == currentBaseOffset,
           coordinator.appliedTextLength <= fullLength,
           coordinator.completedUTF16Length <= uiView.textStorage.length,
           rawPrefixEnd <= sliced.sliceCount {
            let tailStart = sliced.slice.index(sliced.slice.startIndex, offsetBy: rawPrefixEnd)
            let tailSlice = sliced.slice[tailStart...]
            if !tailSlice.contains(where: \.isNewline),
               let firstChar = tailSlice.first, !firstChar.isWhitespace,
               let lastChar = tailSlice.last, !lastChar.isWhitespace {
                if coordinator.appliedTextLength == fullLength { return }
                let trailing = String(tailSlice)
                let replaceRange = NSRange(
                    location: coordinator.completedUTF16Length,
                    length: uiView.textStorage.length - coordinator.completedUTF16Length
                )
                let tailAttr = WriterTypography.attributedParagraph(
                    trailing,
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    paragraphSpacing: 0,
                    justified: false,
                    foregroundColor: foregroundColor
                )
                uiView.textStorage.beginEditing()
                uiView.textStorage.replaceCharacters(in: replaceRange, with: tailAttr)
                uiView.textStorage.endEditing()

                // 快路径不拷贝整段 `String`，仅更新长度与修订号以降低每帧堆分配。
                coordinator.appliedTextLength = fullLength
                coordinator.appliedTextStale = true
                coordinator.textRevision += 1
                uiView.invalidateIntrinsicContentSize()
                return
            }
        }

        let rendered = sliced.prefixed ? ("…\n" + sliced.slice) : String(sliced.slice)
        if !sliced.reset,
           !coordinator.appliedTextStale,
           coordinator.appliedBaseOffset == currentBaseOffset,
           coordinator.appliedText == rendered {
            return
        }

        let paragraphs = WriterTypography.paragraphs(rendered)
        let completed = paragraphs.count > 1 ? Array(paragraphs.dropLast()) : []
        let trailing = paragraphs.last ?? ""

        let spacing = WriterTypography.effectiveParagraphSpacing(size: fontSize, lineHeight: lineHeight)

        // 次快路径：新增了已落定段落（刚跨过换行），从公共已落定段落之后增量追加。
        var commonCompleted = 0
        let maxCommon = min(completed.count, coordinator.completedParagraphs.count)
        while commonCompleted < maxCommon,
              completed[commonCompleted] == coordinator.completedParagraphs[commonCompleted] {
            commonCompleted += 1
        }

        if commonCompleted > 0, commonCompleted == coordinator.completedUTF16PrefixEnds.count {
            let prefixEnd = coordinator.completedUTF16PrefixEnds[commonCompleted - 1]
            if prefixEnd <= uiView.textStorage.length {
                let tailBuild = NSMutableAttributedString()
                var newPrefixEnds = coordinator.completedUTF16PrefixEnds
                var runningEnd = prefixEnd

                for idx in commonCompleted..<completed.count {
                    let paraAttr = WriterTypography.attributedParagraph(
                        completed[idx],
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        paragraphSpacing: spacing,
                        justified: true,
                        foregroundColor: foregroundColor
                    )
                    let sepAttr = WriterTypography.newlineSeparator(
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        paragraphSpacing: spacing,
                        justified: true,
                        foregroundColor: foregroundColor
                    )
                    tailBuild.append(paraAttr)
                    tailBuild.append(sepAttr)
                    runningEnd += paraAttr.length + sepAttr.length
                    newPrefixEnds.append(runningEnd)
                }

                if !trailing.isEmpty {
                    tailBuild.append(WriterTypography.attributedParagraph(
                        trailing,
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        paragraphSpacing: 0,
                        justified: false,
                        foregroundColor: foregroundColor
                    ))
                }

                let replaceRange = NSRange(
                    location: prefixEnd,
                    length: uiView.textStorage.length - prefixEnd
                )
                uiView.textStorage.beginEditing()
                uiView.textStorage.replaceCharacters(in: replaceRange, with: tailBuild)
                uiView.textStorage.endEditing()

                coordinator.completedParagraphs = completed
                coordinator.completedUTF16PrefixEnds = newPrefixEnds
                coordinator.completedUTF16Length = runningEnd
                coordinator.completedRawPrefixEnd = Self.rawTrailingStartOffset(
                    in: sliced.slice,
                    trailing: trailing,
                    hasCompleted: !completed.isEmpty
                )
                coordinator.appliedBaseOffset = currentBaseOffset
                coordinator.appliedTextLength = fullLength
                coordinator.appliedText = rendered
                coordinator.appliedTextStale = false
                coordinator.textRevision += 1
                uiView.invalidateIntrinsicContentSize()
                return
            }
        }

        // 降级保护：窗口截断或重置时执行全量重建。
        applyFullReset(rendered, to: uiView, coordinator: coordinator)
    }

    private func applyFullReset(
        _ rendered: String,
        to uiView: UITextView,
        coordinator: Coordinator
    ) {
        let paragraphs = WriterTypography.paragraphs(rendered)
        let completed = paragraphs.count > 1 ? Array(paragraphs.dropLast()) : []
        let trailing = paragraphs.last ?? ""
        let spacing = WriterTypography.effectiveParagraphSpacing(size: fontSize, lineHeight: lineHeight)

        let full = NSMutableAttributedString()
        var prefixEnds: [Int] = []
        prefixEnds.reserveCapacity(completed.count)

        for paragraph in completed {
            let paraAttr = WriterTypography.attributedParagraph(
                paragraph,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                paragraphSpacing: spacing,
                justified: true,
                foregroundColor: foregroundColor
            )
            let sepAttr = WriterTypography.newlineSeparator(
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                paragraphSpacing: spacing,
                justified: true,
                foregroundColor: foregroundColor
            )
            full.append(paraAttr)
            full.append(sepAttr)
            prefixEnds.append(full.length)
        }

        let completedEnd = full.length
        if !trailing.isEmpty {
            full.append(WriterTypography.attributedParagraph(
                trailing,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                paragraphSpacing: 0,
                justified: false,
                foregroundColor: foregroundColor
            ))
        }

        uiView.attributedText = full
        coordinator.completedParagraphs = completed
        coordinator.completedUTF16PrefixEnds = prefixEnds
        coordinator.completedUTF16Length = completedEnd
        coordinator.appliedText = rendered
        coordinator.appliedTextStale = false
        coordinator.appliedTextLength = rendered.count
        let rawSlice: Substring = coordinator.window.baseOffset > 0 && rendered.hasPrefix("…\n")
            ? rendered.dropFirst(2)
            : rendered[...]
        coordinator.completedRawPrefixEnd = Self.rawTrailingStartOffset(
            in: rawSlice,
            trailing: trailing,
            hasCompleted: !completed.isEmpty
        )
        coordinator.appliedBaseOffset = coordinator.window.baseOffset
        coordinator.textRevision += 1
        uiView.invalidateIntrinsicContentSize()
    }

    /// 计算未渲染尾段在原始 `slice` 中的精确起始字符偏移；含空白/换行歧义时返回 `nil` 以安全回退。
    private static func rawTrailingStartOffset(
        in slice: Substring,
        trailing: String,
        hasCompleted: Bool
    ) -> Int? {
        guard !trailing.isEmpty else { return nil }
        guard let lastNewline = slice.lastIndex(where: \.isNewline) else {
            guard !hasCompleted else { return nil }
            return String(slice) == trailing ? 0 : nil
        }
        let afterNewline = slice.index(after: lastNewline)
        let rawTail = slice[afterNewline...]
        guard String(rawTail) == trailing else { return nil }
        return slice.distance(from: slice.startIndex, to: afterNewline)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UITextView,
        context: Context
    ) -> CGSize? {
        let width = JustifiedText.resolvedProposalWidth(proposal)
        let coordinator = context.coordinator
        if coordinator.cachedRevision == coordinator.textRevision,
           abs(coordinator.cachedWidth - width) < 0.5 {
            return CGSize(width: width, height: coordinator.cachedHeight)
        }
        let measured = uiView.sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude)
        )
        let height = max(1, measured.height)
        coordinator.cachedWidth = width
        coordinator.cachedRevision = coordinator.textRevision
        coordinator.cachedHeight = height
        return CGSize(width: width, height: height)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var appliedText = ""
        var appliedTextStale = false
        var appliedTextLength = 0
        var appliedBaseOffset = 0
        var completedRawPrefixEnd: Int?
        var fontSignature = ""
        var appliedForegroundColor: UIColor?
        var window = StreamingTextWindow()
        var completedParagraphs: [String] = []
        var completedUTF16PrefixEnds: [Int] = []
        var completedUTF16Length = 0
        var textRevision = 0
        var cachedWidth: CGFloat = 0
        var cachedRevision = -1
        var cachedHeight: CGFloat = 0
    }

    private static func signature(fontSize: CGFloat, lineHeight: Double, lineSpacing: CGFloat) -> String {
        "\(fontSize)-\(lineHeight)-\(lineSpacing)"
    }
}
