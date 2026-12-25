// 码字机：单栏对话与全屏正文编辑。
//
// 界面采用对话优先布局，底部常驻输入条；正文承载于独立全屏页面，保障移动端横向展示空间。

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
    /// 页面撤销栈：优先采用窗口撤销栈，回退至备用栈，确保插入与追加操作可逆。
    let undoManager: UndoManager

    @State var controller = WriterController()
    /// 输入框文本与焦点都在子视图里，打字不触发整页重算。
    @State var composer = WriterComposerModel()
    /// 应用级撤销动作（`UndoManager` 只保存 unowned target），由这里登记与清理。
    @State var undoActions: [WriterBodyUndoAction] = []
    /// 撤销栈的菜单状态：栈顶变了，⋯ 里的「撤销 / 重做」跟着变。
    @State var undoState: WriterUndoState
    /// 针对正文插入与追加等可撤销操作展示的专用操作反馈条。
    @State var undoPrompt: WriterUndoPrompt?
    /// 底部控制条（输入栏或多选栏）的测量高度。
    @State private var bottomBarHeight: CGFloat = 0
    /// 对话列的实际宽度，用来算用户气泡 80% 的宽度上限。
    @State private var columnWidth: CGFloat = 0
    /// 标记对话内容高度是否超出可视区域，用于切换对齐布局策略。
    @State private var contentOverflowsViewport = true
    @State private var scrollAnchorMetrics = ScrollAnchorMetrics()
    /// 光标的 UTF-16 偏移。负数表示还没拿到（初始状态），插入正文时按末尾处理。
    @State var cursorOffset = -1
    /// 记录用户是否明确指定过正文插入位置。
    @State var cursorPlaced = false
    /// 对话默认渲染最近 N 条，更早记录按需点「加载更早的对话」展开。
    @State private var visibleMessageCount = 15
    @State private var expandedReasoningIDs: Set<String> = []
    @State var budgetPresented = false
    @State var activeSheet: WriterSheet?
    @State var isExportingBody = false
    @State var bodyExportDocument = PlainTextFileDocument()
    @State var bodyExportFilename = "正文.txt"
    @State var pendingBodyImport: PendingBodyImport?
    /// 消息气泡追加、清理与删除复用单一确认弹窗容器。
    @State var messageAction: MessageAction?
    /// 视口是否处于列表底部；上滑查看历史时暂停自动跟随滚动。
    @State private var isAtBottom = true
    /// 生成完成后的布局稳定过渡窗口。
    @State private var isSettling = false
    /// 列表内容高度缩减时触发强制回滚到底部。
    @State var forceScrollToBottom = false
    /// 多选删除：条目选择态、选中的消息 id。
    @State var selectionMode = false
    @State var selectedMessageIDs: Set<String> = []
    #if DEBUG
    @State private var didMockSend = false
    #endif

    @MainActor
    init(session: ProjectSession) {
        self.session = session
        let manager = WriterUndo.manager()
        self.undoManager = manager
        _undoState = State(initialValue: WriterUndoState(manager: manager))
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
            case .manuscript: return "manuscript"
            case .materials: return "materials"
            case .snapshots: return "snapshots"
            case .bodyRange: return "bodyRange"
            case .sceneBoundary: return "sceneBoundary"
            case .styleLint: return "styleLint"
            case .storyGraph: return "storyGraph"
            case .storyChoices: return "storyChoices"
            case .modelControl: return "modelControl"
            case .pruneMessage(let message): return "prune-\(message.id)"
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
            case .append(let message): return "append-\(message.id)"
            case .rollback(let message): return "rollback-\(message.id)"
            case .cleanup(let message): return "cleanup-\(message.id)"
            case .delete(let message): return "delete-\(message.id)"
            case .deleteMessage(let message): return "delete-message-\(message.id)"
            case .deleteSelected(let count): return "delete-selected-\(count)"
            case .clearAll: return "clear-all"
            }
        }

        var title: String {
            switch self {
            case .append: return "追加到正文？"
            case .rollback: return "回退到此指令"
            case .cleanup: return "清理历史版本？"
            case .delete: return "删除当前版本？"
            case .deleteMessage: return "删除消息？"
            case .deleteSelected(let count): return "删除 \(count) 条消息？"
            case .clearAll: return "清空聊天记录？"
            }
        }

        var confirmTitle: String {
            switch self {
            case .append: return "追加"
            case .rollback: return "回退"
            case .cleanup, .delete, .deleteMessage, .deleteSelected: return "删除"
            case .clearAll: return "清空"
            }
        }

        var confirmRole: ButtonRole? {
            switch self {
            case .append: return nil
            case .rollback, .cleanup, .delete, .deleteMessage, .deleteSelected, .clearAll:
                return .destructive
            }
        }
    }

    var body: some View {
        chatList
            // 采用导航推入页进行确认，避免与系统文件选取器收起时的模态转场冲突。
            .navigationDestination(item: $pendingBodyImport) { pending in
                BodyImportConfirmPage(pending: pending) {
                    performBodyImport(pending)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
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
            // 撤销提示条以浮层展示于输入条上方，不影响对话内容高度。
            .overlay(alignment: .bottom) {
                undoPromptOverlay
            }
            .themeAnimation(Theme.motionLayout, value: undoPrompt?.id)
            .onChange(of: controller.isGenerating) { _, active in
                if active { exitSelection() }
            }
            .onChange(of: controller.instructionToRestore) { _, _ in
                // 发送未成功时，将原指令还原至输入框。
                guard let text = controller.consumeInstructionToRestore() else { return }
                composer.text = text
            }
            .sensoryFeedback(.impact(weight: .light), trigger: controller.isGenerating) { _, _ in store.settings.hapticsEnabled }
            .sensoryFeedback(.success, trigger: session.payload.bodyAppendReceipts.count) { _, _ in store.settings.hapticsEnabled }
            .toolbar { writerToolbar }
            .pageBackground()
            .onChange(of: controller.budgetAlert?.id) { _, newValue in
                budgetPresented = newValue != nil
            }
            .alert(
                messageAction?.title ?? "确认操作",
                isPresented: messageActionBinding
            ) {
                if let action = messageAction {
                    Button(action.confirmTitle, role: action.confirmRole) {
                        performMessageAction(action)
                    }
                }
                Button("取消", role: .cancel) { messageAction = nil }
            }
            .sheet(item: $activeSheet, onDismiss: sheetDidDismiss) { sheet in
                sheetContent(for: sheet)
            }
            .fileExporter(
                isPresented: $isExportingBody,
                document: bodyExportDocument,
                contentType: .plainText,
                defaultFilename: bodyExportFilename
            ) { result in
                switch result {
                case .success:
                    store.toast = "已导出正文"
                case .failure(let error):
                    guard !settingsIsUserCancelled(error) else { return }
                    store.errorMessage = "导出正文失败：\(error.localizedDescription)"
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // 切换至后台时立即持久化增量文本检查点。
                if phase == .background {
                    controller.checkpoint(session: session)
                }
            }
            .onAppear(perform: handleAppear)
            .onDisappear(perform: handleDisappear)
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
        _ = session.ensureNarrativeState()
        if composer.text.isEmpty, !session.payload.composerDraft.isEmpty {
            composer.text = session.payload.composerDraft
        }
        session.refreshDerivedValues()
        if cursorOffset < 0 {
            cursorOffset = session.manuscriptLength
            cursorPlaced = false
        }

        #if DEBUG
        if LaunchArguments.writerFocus == "manuscript" {
            // 延迟呈现正文视图，等待首帧布局渲染完毕。
            Task { @MainActor in
                await Task.yield()
                openSheet(.manuscript)
            }
        }
        if LaunchArguments.streamPreview {
            let message = session.beginAssistantMessage(model: "stream-preview")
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
        controller.checkpoint(session: session)

        // 仅当活跃书稿已切换（而非同书切 Tab）时立即中止旧控制器并清空撤销栈，消除延迟竞态。
        if store.activeProjectID != session.project.id {
            discardUndoActions()
            if controller.isBusy {
                controller.stop()
            }
        }
    }

    // MARK: - 对话

    var windowedMessages: [ChatMessage] {
        Array(session.payload.messages.suffix(visibleMessageCount))
    }

    /// 已经加载出来的消息 id。多选只作用于这一批，隐藏的历史不进选择集。
    var selectableMessageIDs: Set<String> {
        Set(windowedMessages.map(\.id))
    }

    private final class ScrollAnchorMetrics {
        var contentHeight: CGFloat = .greatestFiniteMagnitude
        var viewportHeight: CGFloat = 0
    }

    /// 首帧锚点：内容比视口短时从顶部排（不把内容压在底部），长了才锚底。
    private var scrollAnchor: UnitPoint? {
        guard contentOverflowsViewport else { return nil }
        return isAtBottom && !session.payload.messages.isEmpty ? .bottom : nil
    }

    private var chatList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 采用 VStack 承载已按窗口截断的消息列表，确保动态高度计算精确。
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    if session.payload.messages.count > visibleMessageCount {
                        Button("加载更早的对话") {
                            visibleMessageCount += 30
                        }
                        .font(Font.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.s)
                    }

                    if session.payload.messages.isEmpty {
                        chatEmptyState
                    } else {
                        ForEach(windowedMessages) { message in
                            messageRow(for: message)
                        }
                    }

                    bottomAnchor
                }
                // 对话列宽上限 720；正文栏在行内再按「字号 × 36」收窄。
                .frame(maxWidth: Theme.Layout.chatMaxWidth)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    updateColumnWidth(width)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Theme.Layout.readingMargin)
                .padding(.vertical, Theme.Spacing.m)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    scrollAnchorMetrics.contentHeight = height
                    let overflows = height >= scrollAnchorMetrics.viewportHeight
                    if overflows != contentOverflowsViewport {
                        contentOverflowsViewport = overflows
                    }
                }
            }
            // 初始通过 defaultScrollAnchor 对齐底部，手动滚动后移除锚点以避免干扰用户浏览。
            .defaultScrollAnchor(scrollAnchor)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                scrollAnchorMetrics.viewportHeight = height
                let overflows = scrollAnchorMetrics.contentHeight >= height
                if overflows != contentOverflowsViewport {
                    contentOverflowsViewport = overflows
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
            // iOS 26 的滚动边缘柔化；更早的系统由 Theme 回落成无操作。
            .softScrollEdge()
            .minimizeTabBarOnScroll()
            .simultaneousGesture(
                DragGesture(minimumDistance: 10).onChanged { value in
                    // 检测到下拉手势时取消底部跟随状态，保持当前浏览位置。
                    if value.translation.height > 10, isAtBottom {
                        isAtBottom = false
                    }
                }
            )
            // 跟随器单独成视图：它只读合帧后的 displayTick，
            // 不会让整列气泡跟着高频重算（见 PERFORMANCE.md「消息流式渲染」）。
            .background {
                WriterStreamingFollower(
                    controller: controller,
                    proxy: proxy,
                    isAtBottom: isAtBottom
                )
            }
            .onAppear {
                // 进页落底：首帧位置由 defaultScrollAnchor(.bottom) 给出，
                // 这里等一轮布局后再对齐一次，不在布局前按估算行高算偏移。
                // 动画统一走 motionLayout；减弱动态效果时直接落位。
                Task { @MainActor in
                    await Task.yield()
                    scrollToBottom(
                        proxy,
                        animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)
                    )
                }
            }
            .onChange(of: session.payload.messages.count) { oldCount, newCount in
                // 消息列表窗口滚动时裁剪已选择集合，保持与可见行一致。
                if !selectedMessageIDs.isEmpty {
                    selectedMessageIDs = WriterSelection.pruning(
                        selectedMessageIDs,
                        visible: selectableMessageIDs
                    )
                }
                // 删除/回退会让内容变短，停在原偏移就会露出大片空白；变短时一律回到底部。
                let shouldFollow = forceScrollToBottom || isAtBottom || newCount < oldCount
                forceScrollToBottom = false
                guard shouldFollow else { return }
                isAtBottom = true
                // 用户发出消息是直接操作的结果（emphasis）；助手占位、删除等
                // 属于列表布局变化（layout）。一屏只留一个 emphasis。
                let sentByUser = newCount > oldCount
                    && session.payload.messages.last?.role == .user
                let animation = sentByUser ? Theme.motionEmphasis : Theme.motionLayout
                scrollToBottom(
                    proxy,
                    animation: Theme.motion(animation, reduceMotion: reduceMotion)
                )
            }
            .onChange(of: controller.isGenerating) { _, active in
                guard active else { return }
                isAtBottom = true
                scrollToBottom(
                    proxy,
                    animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)
                )
            }
            .onChange(of: controller.streamingMessageID) { _, messageID in
                // 生成结束：流式气泡换成正式气泡，整段按全文重新排版。
                // 只跟着还在底部的用户落底；已经上滑看历史时保持位置，
                // 让「回到最新」按钮出现就行。
                guard messageID == nil else { return }
                guard isAtBottom else { return }
                settleAtBottom(proxy)
            }
            .overlay(alignment: .bottom) {
                jumpToLatestOverlay(proxy)
                    .zIndex(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func jumpToLatestOverlay(_ proxy: ScrollViewProxy) -> some View {
        // 只在离开底部时出现；水平居中悬浮的玻璃圆形按钮，不与右下角发送键同列撞形。
        ZStack {
            if !isAtBottom {
                FloatingGlassButton(
                    symbol: "chevron.down",
                    label: "回到最新"
                ) {
                    isAtBottom = true
                    forceJumpToBottom(proxy)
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

    /// 插入/追加成功后显示带「撤销」的轻提示。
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

    /// 正文栏宽度上限：字号 × 36，宽屏居中。
    private var bodyMaxWidth: CGFloat {
        let size = WriterTypography.fontSize(
            store.settings.bodyFontSize,
            dynamicTypeSize: dynamicTypeSize
        )
        return WriterTypography.bodyMaxWidth(size: size)
    }

    /// 用户气泡最多占对话列宽的 80%；还没量到列宽时先不限制。
    private var userBubbleMaxWidth: CGFloat? {
        columnWidth > 0 ? columnWidth * WriterTypography.userBubbleWidthRatio : nil
    }

    /// 显式回底：进页、消息发出、生成结束、删除后都走这里，动画只取动效 token。
    private func scrollToBottom(_ proxy: ScrollViewProxy, animation: Animation?) {
        withAnimation(animation) {
            proxy.scrollTo(WriterChatLayout.bottomAnchor, anchor: .bottom)
        }
    }

    /// 「回到最新」专用回底：先让出一步停下惯性滚动，再补一次对齐，避免惯性减速期间 scrollTo 失效。
    private func forceJumpToBottom(_ proxy: ScrollViewProxy) {
        let animation = Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)
        scrollToBottom(proxy, animation: animation)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            scrollToBottom(proxy, animation: animation)
        }
    }

    /// 结束/删除后回底：先让本轮排版落地，滚动才按新高度落点；
    /// 正式气泡还要再排一次版（行内 Markdown、动态字体），下一轮再补一次。
    private func settleAtBottom(_ proxy: ScrollViewProxy) {
        isSettling = true
        Task { @MainActor in
            defer { isSettling = false }
            await Task.yield()
            scrollToBottom(
                proxy,
                animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)
            )
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            scrollToBottom(
                proxy,
                animation: Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)
            )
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

    /// 每项只产出一个视图：流式气泡和普通气泡在 row 内部二选一。
    /// 身份由 `ChatMessage.id` 提供，不用再挂 `.id()`。
    ///
    /// 两种状态共用同一个正文栏宽度，生成结束换气泡时折行位置不变。
    @ViewBuilder
    private func messageRow(for message: ChatMessage) -> some View {
        if controller.isStreaming(message.id) {
            WriterStreamingBubble(controller: controller, bodyMaxWidth: bodyMaxWidth)
        } else {
            bubble(for: message)
        }
    }

    /// 底部哨兵可见 = 用户看着最新内容。只在这里恢复跟随，
    /// 流式内容变高把哨兵推出屏幕时不会被误判成“用户滚上去了”。
    private var bottomAnchor: some View {
        Color.clear
            .frame(height: 1)
            .id(WriterChatLayout.bottomAnchor)
            .onAppear {
                isAtBottom = true
            }
            .onDisappear {
                // 生成中内容变高、生成结束换气泡时，哨兵会先离开屏幕；
                // 那不算用户滚走，不能因此暂停跟随。
                if !controller.isBusy, !isSettling {
                    isAtBottom = false
                }
            }
    }

    @ViewBuilder
    private func bubble(for message: ChatMessage) -> some View {
        let actions = WriterMessageActions(
            copy: { copyToClipboard(message.content) },
            insert: { insertIntoManuscript(message.content, sourceMessageID: message.id) },
            append: { messageAction = .append(message) },
            regenerate: {
                controller.regenerate(messageID: message.id, session: session, store: store)
            },
            rollback: { messageAction = .rollback(message) },
            selectVariant: { index in
                session.selectVariant(index, for: message.id)
            },
            cleanupVersions: { messageAction = .cleanup(message) },
            deleteVariant: { messageAction = .delete(message) },
            toggleSelection: { toggleSelection(message.id) },
            beginSelection: { beginSelection(message.id) }
        )
        let row = WriterMessageBubble(
            message: message,
            isBusy: controller.isBusy,
            isSelecting: selectionMode,
            isSelected: selectedMessageIDs.contains(message.id),
            isInterrupted: session.isInterrupted(message.id),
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

        // 操作收进长按菜单，避免在每条气泡下重复排列常驻图标。
        menuAnchor(row, message: message)
    }

    /// 长按弹出无预览卡片、无空白玻璃的原生液态玻璃 UIMenu（原地就近弹出）。
    @ViewBuilder
    private func menuAnchor<Row: View>(_ row: Row, message: ChatMessage) -> some View {
        if selectionMode {
            row
        } else {
            NoPreviewContextMenu(sections: contextMenuSections(for: message)) {
                row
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
