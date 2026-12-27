// 正文编辑区：包装 UITextView 以获取光标位置并按字符偏移滚动。

import CoreModelKit
import SwiftUI
import UIKit

/// 章节跳转请求。
///
/// 使用 UUID 标识每次跳转，确保重复点击同一章节也能触发滚动。
struct ManuscriptScrollRequest: Equatable {
    let id = UUID()
    let location: Int
}

/// 外部触发编辑器同步提交挂起输入的句柄。
@MainActor
final class ManuscriptTextEditorFlusher {
    fileprivate var handler: (() -> Void)?

    /// 立即取消防抖定时器并把 `UITextView` 中尚未提交的文本与光标写回会话。
    func flush() {
        handler?()
    }
}

/// 正文编辑器。
///
/// 用 UITextView 而不是 SwiftUI 的 `TextEditor`，是为了拿到真实光标偏移（「插入正文」
/// 的落点）和按 UTF-16 偏移滚动（章节跳转）。文本通过窗口编辑页的 `session.updateEditorText`
/// 双向同步，只更新当前加载的分页窗口，不拼回全文。
struct ManuscriptTextEditor: UIViewRepresentable {

    /// 当前窗口的正文文本（由外部接到 `session.editorText`）。
    var text: String

    /// 光标的 UTF-16 偏移。负数表示还没拿到（初始状态），此时按末尾处理。
    @Binding var cursor: Int

    /// 非 nil 时滚到指定偏移，并把光标放在那里。
    var scrollRequest: ManuscriptScrollRequest?

    /// 正文字号，来自「外观」设置（`AppSettings.bodyFontSize`）。
    var fontSize: CGFloat = 18

    /// 正文行高倍数，与阅读页和写作气泡共用同一配置。
    var lineHeight: Double = WriterTypography.lineHeight

    /// 正文被外部改动过的次数（`ProjectSession.manuscriptRevision`）。
    ///
    /// 仅在版本号递增时全量同步文本至 UITextView，避免常规输入引发频繁文本比较与光标重置。
    var revision: Int = 0

    /// 阅读状态传 false：不弹键盘、不触发编辑回调，但仍可滚动与选择插入位置。
    var isEditable: Bool = true

    /// 退出编辑或切窗前同步冲刷挂起文本的句柄。
    var flusher: ManuscriptTextEditorFlusher? = nil

    /// 文本编辑提交回调：附带原文本坐标系中的编辑范围与替换后 UTF-16 长度（不确定时为 `nil`）。
    var onTextEdit: ((_ updatedText: String, _ editedRange: NSRange?, _ replacementUTF16Length: Int) -> Void)? = nil

    /// 用户亲手点过正文/挪过光标时回调；用来区分「默认文末」和「明确插入点」。
    var onCursorInteraction: (() -> Void)? = nil

    /// 选区变化（读写都回调）。改写条在选区非空时出现。
    var onSelectionChange: ((NSRange) -> Void)? = nil

    /// 暴露 `UITextView` 原生撤销栈供编辑页 ⋯ 菜单使用。
    var onUndoManagerReady: ((UndoManager?) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let palette = context.environment.editorialPalette
        let view = UITextView()
        view.font = Self.manuscriptFont(ofSize: fontSize)
        view.backgroundColor = .clear
        view.textColor = palette.inkUIColor
        view.textContainerInset = UIEdgeInsets(
            top: Theme.Spacing.l,
            left: Theme.Layout.readingMargin,
            bottom: Theme.Spacing.xl,
            right: Theme.Layout.readingMargin
        )
        view.textContainer.lineFragmentPadding = 0
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.isEditable = isEditable
        view.isSelectable = true
        view.text = text
        WriterTypography.applyManuscriptTypography(
            to: view,
            fontSize: fontSize,
            lineHeight: lineHeight,
            foregroundColor: palette.inkUIColor
        )
        // 打开书稿时默认将光标置于末尾，便于继续写作。
        let end = (text as NSString).length
        view.selectedRange = NSRange(location: end, length: 0)
        context.coordinator.appliedRevision = revision
        context.coordinator.appliedFontSize = fontSize
        context.coordinator.appliedLineHeight = lineHeight
        context.coordinator.appliedTheme = palette.theme
        // 延迟绑定代理，防止初始化设置触发状态同步回调。
        view.delegate = context.coordinator
        context.coordinator.bindFlusher(to: view)
        context.coordinator.reportUndoManagerIfNeeded(view.undoManager)
        return view
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        uiView.delegate = nil
        coordinator.flushAndClear(from: uiView)
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        // 视图重建后刷新委托持有的 Binding。
        context.coordinator.parent = self
        context.coordinator.bindFlusher(to: uiView)
        context.coordinator.reportUndoManagerIfNeeded(uiView.undoManager)

        if uiView.isEditable != isEditable {
            uiView.isEditable = isEditable
            if !isEditable {
                uiView.resignFirstResponder()
            } else {
                // 切换至编辑模式时自动激活键盘；延迟至下一事件循环以确保编辑属性生效。
                Task { @MainActor in
                    await Task.yield()
                    guard uiView.isEditable, uiView.window != nil else { return }
                    uiView.becomeFirstResponder()
                }
            }
        }

        let palette = context.environment.editorialPalette
        let typographyChanged = context.coordinator.appliedFontSize != fontSize
            || context.coordinator.appliedLineHeight != lineHeight
            || context.coordinator.appliedTheme != palette.theme

        // 仅在外部改动（插入、撤销、导入）时重载文本。
        if context.coordinator.appliedRevision != revision {
            // 外部替换会覆盖编辑器里的内容，挂起的旧文本提交必须先取消。
            context.coordinator.cancelPendingWrites()
            // 这里改文字/选区会同步回调 delegate，回调里不能反过来改 SwiftUI 状态。
            context.coordinator.isUpdating = true
            context.coordinator.appliedRevision = revision
            context.coordinator.appliedFontSize = fontSize
            context.coordinator.appliedLineHeight = lineHeight
            context.coordinator.appliedTheme = palette.theme
            uiView.textColor = palette.inkUIColor
            uiView.text = text
            WriterTypography.applyManuscriptTypography(
                to: uiView,
                fontSize: fontSize,
                lineHeight: lineHeight,
                foregroundColor: palette.inkUIColor
            )
            let length = (text as NSString).length
            let safe = cursor < 0 ? length : min(cursor, length)
            uiView.selectedRange = NSRange(location: safe, length: 0)
            context.coordinator.isUpdating = false
        } else if typographyChanged {
            context.coordinator.isUpdating = true
            context.coordinator.appliedFontSize = fontSize
            context.coordinator.appliedLineHeight = lineHeight
            context.coordinator.appliedTheme = palette.theme
            uiView.textColor = palette.inkUIColor
            let selected = uiView.selectedRange
            WriterTypography.applyManuscriptTypography(
                to: uiView,
                fontSize: fontSize,
                lineHeight: lineHeight,
                foregroundColor: palette.inkUIColor
            )
            uiView.selectedRange = selected
            context.coordinator.isUpdating = false
        }

        // 章节跳转只滚位置，不动文字，所以放在 revision 判断之外。
        if let request = scrollRequest, request.id != context.coordinator.lastScrollID {
            context.coordinator.lastScrollID = request.id
            context.coordinator.scroll(uiView, to: request.location)
        }
    }

    private static func manuscriptFont(ofSize size: CGFloat) -> UIFont {
        UIFont.systemFont(ofSize: size, weight: .regular)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ManuscriptTextEditor
        var lastScrollID: UUID?
        /// `updateUIView` 正在改控件：这段时间内的选区回调不能写回 SwiftUI 状态。
        var isUpdating = false
        /// 已经回灌给 UITextView 的外部改动版本。
        var appliedRevision = -1
        var appliedFontSize: CGFloat = 0
        var appliedLineHeight: Double = 0
        var appliedTheme: LightPaperTheme?
        /// 上一次回调过的选区长度；用来区分「光标移动」和「选区变化」。
        var lastSelectionLength = 0
        /// 正文提交防抖：停止输入 400ms 才把整串交给 session。
        ///
        /// 输入停止后统一提交文本，避免逐字读取长文本造成主线程卡顿。
        private var pendingCommit: Task<Void, Never>?
        /// 光标同步防抖。章节高亮/插入位置的精度 120ms 足够。
        private var pendingCursor: Task<Void, Never>?
        /// 是否有还没提交给 session 的输入。没有就不必重复提交同一份文本。
        private var hasPendingText = false
        /// 当前防抖窗口内累积的编辑范围（原文本 UTF-16 坐标系）与替换长度。
        private var pendingEditRange: NSRange?
        private var pendingReplacementLength = 0
        private var expectedTextLengthAfterPendingEdit: Int?
        private var editSpanUncertain = false
        private weak var lastReportedUndoManager: UndoManager?

        init(_ parent: ManuscriptTextEditor) {
            self.parent = parent
            super.init()
        }

        func bindFlusher(to textView: UITextView) {
            parent.flusher?.handler = { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.flushPending(from: textView)
            }
        }

        func flushAndClear(from textView: UITextView) {
            flushPending(from: textView)
            parent.flusher?.handler = nil
        }

        private func flushPending(from textView: UITextView) {
            pendingCommit?.cancel()
            pendingCommit = nil
            commitText(from: textView)
            pendingCursor?.cancel()
            pendingCursor = nil
            commitCursor(from: textView)
        }

        func reportUndoManagerIfNeeded(_ manager: UndoManager?) {
            guard let manager, manager !== lastReportedUndoManager else { return }
            lastReportedUndoManager = manager
            let onReady = parent.onUndoManagerReady
            Task { @MainActor in
                onReady?(manager)
            }
        }

        /// 外部内容更新前取消挂起的防抖写入任务，避免旧数据回写。
        func cancelPendingWrites() {
            pendingCommit?.cancel()
            pendingCommit = nil
            pendingCursor?.cancel()
            pendingCursor = nil
            hasPendingText = false
            pendingEditRange = nil
            pendingReplacementLength = 0
            expectedTextLengthAfterPendingEdit = nil
            editSpanUncertain = false
        }

        private func commitText(from textView: UITextView) {
            guard hasPendingText, textView.markedTextRange == nil else { return }
            hasPendingText = false
            let range = editSpanUncertain ? nil : pendingEditRange
            let replacementLength = pendingReplacementLength
            pendingEditRange = nil
            pendingReplacementLength = 0
            expectedTextLengthAfterPendingEdit = nil
            editSpanUncertain = false
            parent.onTextEdit?(textView.text ?? "", range, replacementLength)
        }

        private func commitCursor(from textView: UITextView) {
            let location = textView.selectedRange.location
            if parent.cursor != location {
                parent.cursor = location
            }
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            if textView.markedTextRange != nil {
                editSpanUncertain = true
                expectedTextLengthAfterPendingEdit = nil
                return true
            }
            let currentLength = (textView.text as NSString?)?.length ?? 0
            let replacementLength = (text as NSString).length
            expectedTextLengthAfterPendingEdit = currentLength - range.length + replacementLength
            guard !editSpanUncertain else { return true }
            if !hasPendingText || pendingEditRange == nil {
                pendingEditRange = range
                pendingReplacementLength = replacementLength
                return true
            }
            guard var existing = pendingEditRange else { return true }
            let oldStart = existing.location
            let oldRepEnd = oldStart + pendingReplacementLength
            let editEnd = range.location + range.length
            if range.location >= oldStart && editEnd <= oldRepEnd {
                pendingReplacementLength = pendingReplacementLength - range.length + replacementLength
            } else if range.location >= oldRepEnd {
                let gap = range.location - oldRepEnd
                existing.length += gap + range.length
                pendingReplacementLength += gap + replacementLength
            } else if editEnd <= oldStart {
                let gap = oldStart - editEnd
                existing.location = range.location
                existing.length += gap + range.length
                pendingReplacementLength += gap + replacementLength
            } else {
                editSpanUncertain = true
                return true
            }
            pendingEditRange = existing
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            if textView.markedTextRange != nil {
                editSpanUncertain = true
                expectedTextLengthAfterPendingEdit = nil
                return
            }
            if let expected = expectedTextLengthAfterPendingEdit,
               (textView.text as NSString?)?.length != expected {
                pendingEditRange = nil
                editSpanUncertain = true
            }
            hasPendingText = true
            pendingCommit?.cancel()
            let delay = Duration.milliseconds(400)
            pendingCommit = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, let textView else { return }
                self.commitText(from: textView)
                self.pendingCommit = nil
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            // 收起键盘或离开页面时立即提交，刷新防抖窗口内未落盘的输入。
            flushPending(from: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isUpdating else { return }
            // 仅在选区存在或状态改变时触发回调，降低视图刷新频次。
            let range = textView.selectedRange
            if range.length > 0 || lastSelectionLength > 0 {
                parent.onSelectionChange?(range)
            }
            lastSelectionLength = range.length
            // 只读模式下即时同步光标位置；编辑模式采用 120ms 防抖同步。
            parent.onCursorInteraction?()
            if !parent.isEditable {
                let location = textView.selectedRange.location
                if parent.cursor != location {
                    Task { @MainActor [weak self] in
                        guard let self, !self.parent.isEditable else { return }
                        if self.parent.cursor != location {
                            self.parent.cursor = location
                        }
                    }
                }
                return
            }
            pendingCursor?.cancel()
            let delay = Duration.milliseconds(120)
            pendingCursor = Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, let textView else { return }
                self.commitCursor(from: textView)
                self.pendingCursor = nil
            }
        }

        func scroll(_ textView: UITextView, to location: Int) {
            let length = (textView.text as NSString).length
            let safe = min(max(location, 0), length)
            // 程序化滚动跳过用户交互标记，避免误识别为手动点击。
            isUpdating = true
            textView.selectedRange = NSRange(location: safe, length: 0)
            isUpdating = false
            textView.scrollRangeToVisible(NSRange(location: safe, length: 0))
        }
    }
}


