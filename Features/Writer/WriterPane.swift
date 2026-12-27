// 码字机：单栏对话与全屏正文编辑。
//
// 界面采用对话优先布局，底部常驻输入条；正文承载于独立全屏页面，保障移动端横向展示空间。

import CoreModelKit
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct WriterPane: View {
    @Environment(AppStore.self) var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    /// 减弱动态效果：位移/缩放退化成直接落位。
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    let session: ProjectSession
    /// 页面撤销栈：来自 SwiftUI 原生 `@Environment(\.undoManager)`。
    @Environment(\.undoManager) var undoManager

    @State var controller: WriterController
    /// 输入框文本与焦点都在子视图里，打字不触发整页重算。
    @State var composer = WriterComposerModel()
    /// 应用级撤销动作（`UndoManager` 只保存 unowned target），由这里登记与清理。
    @State var undoActions: [WriterBodyUndoAction] = []
    /// 撤销栈的菜单状态：按需在视图出现或环境 `UndoManager` 变化时创建，避免 `init` 急切抖动通知中心。
    @State var undoState: WriterUndoState?
    /// 针对正文插入与追加等可撤销操作展示的专用操作反馈条。
    @State var undoPrompt: WriterUndoPrompt?
    /// 底部控制条（输入栏或多选栏）的测量高度。
    @State private var bottomBarHeight: CGFloat = 0
    /// 对话列的实际宽度，用来算用户气泡 80% 的宽度上限。
    @State private var columnWidth: CGFloat = 0
    /// 光标的 UTF-16 偏移。负数表示还没拿到（初始状态），插入正文时按末尾处理。
    @State var cursorOffset = -1
    /// 记录用户是否明确指定过正文插入位置。
    @State var cursorPlaced = false
    /// 对话默认渲染最近 N 条，更早记录按需点「加载更早的对话」展开。
    @State private var visibleMessageCount = 15
    @State private var expandedReasoningIDs: Set<String> = []
    @State var activeSheet: WriterSheet?
    @State var isExportingBody = false
    @State var isImportingBody = false
    @State var bodyExportDocument = PlainTextFileDocument()
    @State var bodyExportFilename = "正文.txt"
    @State var bodyExportContentType: UTType = .plainText
    @State var pendingBodyImport: PendingBodyImport?
    /// 消息气泡追加、清理与删除复用单一确认弹窗容器。
    @State var messageAction: MessageAction?
    /// iOS 18 原生滚动位置与底部邻近状态（零手动偏移状态机与 60ms sleep）。
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    /// 多选删除：条目选择态、选中的消息 id。
    @State var selectionMode = false
    @State var selectedMessageIDs: Set<String> = []
    #if DEBUG
    @State private var didMockSend = false
    #endif

    @MainActor
    init(session: ProjectSession) {
        self.session = session
        _controller = State(initialValue: WriterController(streaming: session.streaming))
    }

    enum WriterSheet: Identifiable, Hashable {
        case manuscript
        case materials
        case snapshots
        case bodyRange
        case sceneBoundary
        case styleLint
        case storyGraph
        case storyChoices
        case modelControl
        case pruneMessage(ChatMessage)

        var id: String {
            switch self {
            case .manuscript: "manuscript"
            case .materials: "materials"
            case .snapshots: "snapshots"
            case .bodyRange: "bodyRange"
            case .sceneBoundary: "sceneBoundary"
            case .styleLint: "styleLint"
            case .storyGraph: "storyGraph"
            case .storyChoices: "storyChoices"
            case .modelControl: "modelControl"
            case .pruneMessage(let message): "prune-\(message.id)"
            }
        }
    }

    /// 已经读进内存、等着确认替换正文的文件。
    struct PendingBodyImport: Identifiable, Hashable {
        let id = UUID()
        let filename: String
        let text: String

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    /// 带「撤销」的轻提示。一次只显示一条，几秒后自动消失。
    struct WriterUndoPrompt: Identifiable {
        let id = UUID()
        let text: String
        let action: () -> Void
    }

    enum MessageAction: Identifiable {
        case append(ChatMessage)
        case rollback(ChatMessage)
        case cleanup(ChatMessage)
        case delete(ChatMessage)
        case deleteMessage(ChatMessage)
        case deleteSelected(Int)
        case clearAll

        var id: String {
            switch self {
            case .append(let message): "append-\(message.id)"
            case .rollback(let message): "rollback-\(message.id)"
            case .cleanup(let message): "cleanup-\(message.id)"
            case .delete(let message): "delete-\(message.id)"
            case .deleteMessage(let message): "delete-message-\(message.id)"
            case .deleteSelected(let count): "delete-selected-\(count)"
            case .clearAll: "clear-all"
            }
        }

        var title: String {
            switch self {
            case .append: "追加到正文？"
            case .rollback: "回退到此指令"
            case .cleanup: "清理历史版本？"
            case .delete: "删除当前版本？"
            case .deleteMessage: "删除消息？"
            case .deleteSelected(let count): "删除 \(count) 条消息？"
            case .clearAll: "清空聊天记录？"
            }
        }

        var confirmTitle: String {
            switch self {
            case .append: "追加"
            case .rollback: "回退"
            case .cleanup, .delete, .deleteMessage, .deleteSelected: "删除"
            case .clearAll: "清空"
            }
        }

        var confirmRole: ButtonRole? {
            switch self {
            case .append: nil
            case .rollback, .cleanup, .delete, .deleteMessage, .deleteSelected, .clearAll: .destructive
            }
        }
    }

    var body: some View {
        chatList
            .navigationDestination(item: $pendingBodyImport) { pending in
                BodyImportConfirmPage(pending: pending) {
                    performBodyImport(pending)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomBarInset
            }
            .overlay(alignment: .bottom) {
                undoPromptOverlay
            }
            .themeAnimation(Theme.motionLayout, value: undoPrompt?.id)
            .onChange(of: controller.isGenerating) { _, active in
                if active { exitSelection() }
            }
            .onChange(of: controller.instructionToRestore) { _, _ in
                guard let text = controller.consumeInstructionToRestore() else { return }
                composer.text = text
            }
            .sensoryFeedback(.impact(weight: .light), trigger: controller.isGenerating) { _, _ in store.settings.hapticsEnabled }
            .sensoryFeedback(.success, trigger: session.payload.bodyAppendReceipts.count) { _, _ in store.settings.hapticsEnabled }
            .toolbar { writerToolbar }
            .pageBackground()
            .alert(
                messageAction?.title ?? "确认操作",
                isPresented: messageActionBinding
            ) {
                messageAlertActions
            }
            .sheet(item: $activeSheet, onDismiss: sheetDidDismiss) { sheet in
                sheetContent(for: sheet)
            }
            .fileImporter(
                isPresented: $isImportingBody,
                allowedContentTypes: TextFileCodec.importContentTypes
            ) { result in
                handleBodyImport(result)
            }
            .fileExporter(
                isPresented: $isExportingBody,
                document: bodyExportDocument,
                contentType: bodyExportContentType,
                defaultFilename: bodyExportFilename
            ) { result in
                switch result {
                case .success:
                    store.feedback.toast = "已导出正文"
                case .failure(let error):
                    guard !settingsIsUserCancelled(error) else { return }
                    store.feedback.errorMessage = "导出正文失败：\(error.localizedDescription)"
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    session.streaming.checkpoint()
                }
            }
            .onChange(of: undoManager, initial: true) { _, manager in
                guard let manager else {
                    undoState = nil
                    return
                }
                if undoState?.manager !== manager {
                    undoState = WriterUndoState(manager: manager)
                }
            }
            .onAppear(perform: handleAppear)
            .onDisappear(perform: handleDisappear)
    }

    private var bottomBarInset: some View {
        VStack(spacing: Theme.Spacing.xs) {
            WriterToolStatusLine(controller: controller)
            bottomBar
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { height in
            updateBottomBarHeight(height)
        }
    }

    @ViewBuilder
    private var messageAlertActions: some View {
        if let action = messageAction {
            Button(action.confirmTitle, role: action.confirmRole) {
                performMessageAction(action)
            }
        }
        Button("取消", role: .cancel) { messageAction = nil }
    }

    @ToolbarContentBuilder
    private var writerToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            modelMenu
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                openSheet(.manuscript)
            } label: {
                Image(systemName: "doc.text")
            }
            .disabled(controller.isBusy)
            .accessibilityLabel("正文")

            Menu {
                writerMenu
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("更多写作操作")
        }
    }

    private func handleAppear() {
        _ = session.narrative.ensureState()
        if composer.text.isEmpty, !session.conversation.composerDraft.isEmpty {
            composer.text = session.conversation.composerDraft
        }
        session.refreshDerivedValues()
        if cursorOffset < 0 {
            cursorOffset = session.manuscriptLength
            cursorPlaced = false
        }

        #if DEBUG
        if LaunchArguments.writerFocus == "manuscript" {
            Task { @MainActor in
                await Task.yield()
                openSheet(.manuscript)
            }
        }
        if LaunchArguments.streamPreview {
            let message = session.conversation.beginAssistantMessage(model: "stream-preview")
            let preview = """
            第一段测试预览文本，用于检验流式排版、行高与段落间距。

            第二段测试预览文本，用于检验多段落滚动与气泡高度自适应。
            """
            controller.debugStartPreview(text: preview, messageID: message.id)
        }
        if LaunchArguments.mockStream, LaunchArguments.mockAutoSend, !didMockSend {
            didMockSend = true
            Task { @MainActor in
                await Task.yield()
                _ = controller.send(
                    "继续写下一段测试正文。",
                    session: session,
                    store: store
                )
            }
        }
        #endif
    }

    private func handleDisappear() {
        dismissKeyboard()
        session.streaming.checkpoint()

        // 切 Tab 保留会话级流式任务；仅在切书时清空撤销栈并终止旧书生成。
        if store.sessionRegistry.activeProjectID != session.project.id {
            discardUndoActions()
            if controller.isBusy {
                controller.stop()
            }
        }
    }

    // MARK: - 对话

    var windowedMessages: [ChatMessage] {
        Array(session.conversation.messages.suffix(visibleMessageCount))
    }

    var selectableMessageIDs: Set<String> {
        Set(windowedMessages.map(\.id))
    }

    private var chatList: some View {
        ScrollView {
            chatScrollContent
        }
        .defaultScrollAnchor(.bottom)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let distanceFromBottom = geometry.contentSize.height
                - (geometry.contentOffset.y + geometry.containerSize.height)
            return distanceFromBottom <= 120
        } action: { _, nearBottom in
            if nearBottom != isAtBottom {
                isAtBottom = nearBottom
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollIndicators(.hidden)
        .softScrollEdge()
        .minimizeTabBarOnScroll()
        .background {
            WriterStreamingFollower(
                controller: controller,
                scrollPosition: $scrollPosition,
                isAtBottom: isAtBottom
            )
        }
        .onChange(of: session.conversation.messages.count) { oldCount, newCount in
            handleMessagesCountChange(oldCount: oldCount, newCount: newCount)
        }
        .onChange(of: controller.isGenerating) { _, active in
            guard active else { return }
            isAtBottom = true
            scrollToBottom(animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion))
        }
        .overlay(alignment: .bottom) {
            jumpToLatestOverlay
                .zIndex(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var chatScrollContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            if session.conversation.messages.count > visibleMessageCount {
                olderMessagesButton
            }
            chatMessagesBody
        }
        .frame(maxWidth: Theme.Layout.chatMaxWidth)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            updateColumnWidth(width)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.Layout.readingMargin)
        .padding(.vertical, Theme.Spacing.m)
    }

    private var olderMessagesButton: some View {
        Button("加载更早的对话") {
            visibleMessageCount += 30
        }
        .font(Font.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.s)
    }

    @ViewBuilder
    private var chatMessagesBody: some View {
        if session.conversation.messages.isEmpty {
            chatEmptyState
        } else {
            ForEach(windowedMessages) { message in
                messageRow(for: message)
            }
        }
    }

    private func handleMessagesCountChange(oldCount: Int, newCount: Int) {
        if !selectedMessageIDs.isEmpty {
            selectedMessageIDs = WriterSelection.pruning(
                selectedMessageIDs,
                visible: selectableMessageIDs
            )
        }
        guard isAtBottom || newCount < oldCount else { return }
        let sentByUser = newCount > oldCount
            && session.conversation.messages.last?.role == .user
        let animation = sentByUser ? Theme.motionEmphasis : Theme.motionLayout
        scrollToBottom(animation: Theme.motion(animation, reduceMotion: reduceMotion))
    }

    func scrollToBottomNow() {
        isAtBottom = true
        scrollToBottom(animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion))
    }

    private var jumpToLatestOverlay: some View {
        ZStack {
            if !isAtBottom {
                FloatingGlassButton(
                    symbol: "chevron.down",
                    label: "回到最新"
                ) {
                    scrollToBottomNow()
                }
                .padding(.bottom, Theme.Spacing.s)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity)
                )
            }
        }
        .themeAnimation(Theme.motionLayout, value: isAtBottom)
    }

    private func updateColumnWidth(_ width: CGFloat) {
        guard width > 0, width != columnWidth else { return }
        columnWidth = width
    }

    private func updateBottomBarHeight(_ height: CGFloat) {
        guard height > 0, height != bottomBarHeight else { return }
        bottomBarHeight = height
    }

    func presentUndoPrompt(_ text: String, undo: @escaping () -> Void) {
        undoPrompt = WriterUndoPrompt(text: text, action: undo)
    }

    @ViewBuilder
    private var undoPromptOverlay: some View {
        if let prompt = undoPrompt {
            undoPromptView(prompt)
                .glassStack()
                .padding(.bottom, bottomBarHeight + Theme.Spacing.s)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .bottom).combined(with: .opacity)
                )
                .task(id: prompt.id) {
                    try? await Task.sleep(for: .seconds(4))
                    guard !Task.isCancelled else { return }
                    undoPrompt = nil
                }
        }
    }

    private func undoPromptView(_ prompt: WriterUndoPrompt) -> some View {
        HStack(spacing: Theme.Spacing.s) {
            Text(prompt.text)
                .font(Theme.label)
                .foregroundStyle(.primary)
            Button("撤销") {
                undoPrompt = nil
                prompt.action()
            }
            .font(Font.subheadline.weight(.semibold))
            .foregroundStyle(palette.accent)
            .buttonStyle(.plain)
            .frame(
                minWidth: Theme.Layout.hitTarget,
                minHeight: Theme.Layout.hitTarget
            )
            .contentShape(Rectangle())
        }
        .padding(.leading, Theme.Spacing.l)
        .padding(.trailing, Theme.Spacing.xs)
        .glassSurface(Capsule())
        .accessibilityElement(children: .contain)
    }

    private var bodyMaxWidth: CGFloat {
        let size = WriterTypography.fontSize(
            store.settings.bodyFontSize,
            dynamicTypeSize: dynamicTypeSize
        )
        return WriterTypography.bodyMaxWidth(size: size)
    }

    private var userBubbleMaxWidth: CGFloat? {
        columnWidth > 0 ? columnWidth * WriterTypography.userBubbleWidthRatio : nil
    }

    private func scrollToBottom(animation: Animation?) {
        withAnimation(animation) {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    private var chatEmptyState: some View {
        VStack(spacing: Theme.Spacing.s) {
            Image(systemName: "text.bubble")
                .font(Font.title2)
                .foregroundStyle(.tertiary)
            Text("从这里开始写")
                .font(Font.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.xxl * 2)
    }

    @ViewBuilder
    private func messageRow(for message: ChatMessage) -> some View {
        if controller.isStreaming(message.id) {
            WriterStreamingBubble(controller: controller, bodyMaxWidth: bodyMaxWidth)
        } else {
            bubble(for: message)
        }
    }

    @ViewBuilder
    private func bubble(for message: ChatMessage) -> some View {
        let actions = WriterMessageActions(
            selectVariant: { index in
                session.conversation.selectVariant(index, for: message.id)
            },
            toggleSelection: { toggleSelection(message.id) }
        )
        let row = WriterMessageBubble(
            message: message,
            isBusy: controller.isBusy,
            isSelecting: selectionMode,
            isSelected: selectedMessageIDs.contains(message.id),
            isInterrupted: session.conversation.isInterrupted(message.id),
            bodyMaxWidth: bodyMaxWidth,
            userBubbleMaxWidth: userBubbleMaxWidth,
            isReasoningExpanded: expandedReasoningIDs.contains(message.id),
            onToggleReasoning: {
                if expandedReasoningIDs.contains(message.id) {
                    expandedReasoningIDs.remove(message.id)
                } else {
                    expandedReasoningIDs.insert(message.id)
                }
            },
            actions: actions
        )

        menuAnchor(row, message: message)
    }

    @ViewBuilder
    private func menuAnchor<Row: View>(_ row: Row, message: ChatMessage) -> some View {
        if selectionMode {
            row
        } else {
            row.contextMenu {
                bubbleContextMenu(for: message)
            }
        }
    }
}

private struct WriterToolStatusLine: View {
    let controller: WriterController

    var body: some View {
        if let status = controller.activeToolStatus, !status.isEmpty {
            AppStatusLine(kind: .progress, text: status)
                .padding(.horizontal, Theme.Spacing.l)
        }
    }
}
