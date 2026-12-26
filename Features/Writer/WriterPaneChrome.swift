import CoreModelKit
import Foundation
import SwiftUI
import CoreLLMKit
import CoreNarrativeKit

extension WriterPane {

    // MARK: - 顶栏

    @ViewBuilder
    var writerMenu: some View {
        // 菜单内常驻撤销与重做操作入口。
        Button {
            undoState.undo()
        } label: {
            Label(undoState.undoTitle, systemImage: "arrow.uturn.backward")
        }
        .disabled(!undoState.canUndo)

        Button {
            undoState.redo()
        } label: {
            Label(undoState.redoTitle, systemImage: "arrow.uturn.forward")
        }
        .disabled(!undoState.canRedo)

        Divider()

        Button {
            openSheet(.snapshots)
        } label: {
            Label("提示词回看", systemImage: "text.magnifyingglass")
        }
        Button {
            openSheet(.materials)
        } label: {
            Label("写作资料", systemImage: "book.closed")
        }
        Button {
            openSheet(.styleLint)
        } label: {
            Label("行文观感", systemImage: "wand.and.stars")
        }
        Button {
            openSheet(.storyGraph)
        } label: {
            Label("剧情线", systemImage: "arrow.triangle.branch")
        }
        Button {
            openSheet(.storyChoices)
        } label: {
            Label("剧情走向", systemImage: "sparkles")
        }
        .disabled(controller.isBusy)

        Menu {
            Picker("叙事视角", selection: activePOVBinding) {
                Text("全知（不限）").tag(String?.none)
                ForEach(povCharacterOptions) { character in
                    Text(character.name).tag(String?.some(character.id))
                }
            }
        } label: {
            Label("叙事视角：\(activePOVLabel)", systemImage: "eye")
        }
        .disabled(controller.isBusy)

        Button {
            openSheet(.bodyRange)
        } label: {
            Label("正文发送范围…", systemImage: "text.alignleft")
        }
        Button {
            openSheet(.sceneBoundary)
        } label: {
            Label("换场起点…", systemImage: "scope")
        }
        .disabled(controller.isBusy)
        Button {
            if let last = windowedMessages.last {
                beginSelection(last.id)
            }
        } label: {
            Label("多选消息", systemImage: "checklist")
        }
        .disabled(controller.isBusy || session.payload.messages.isEmpty)

        Divider()

        Button {
            dismissKeyboard()
            // 延迟调用文件选择器，确保当前菜单收起转场完毕。
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                DocumentPickerPresenter.present(allowedContentTypes: [.plainText, .text]) { result in
                    handleBodyImport(result)
                }
            }
        } label: {
            Label("导入正文…", systemImage: "square.and.arrow.down")
        }
        .disabled(controller.isBusy)

        Button {
            prepareBodyExport()
        } label: {
            Label("导出正文…", systemImage: "square.and.arrow.up")
        }
        .disabled(controller.isBusy || session.manuscriptCharacterCount == 0)

        Divider()

        if session.payload.continuationAnchor == nil {
            Button {
                setAnchor()
            } label: {
                Label("放置续写锚", systemImage: "bookmark")
            }
            .disabled(controller.isBusy || cursorOffset < 0)
        } else {
            Button {
                clearAnchor()
            } label: {
                Label("取消续写锚点", systemImage: "bookmark.slash")
            }
            .disabled(controller.isBusy)
        }
    }

    private var povCharacterOptions: [EntityPage] {
        _ = session.narrative.revision
        guard let state = session.narrative.state?.currentState() else { return [] }
        return state.entityPages.values
            .filter { $0.enabled && $0.kind == .character }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var activePOVLabel: String {
        _ = session.narrative.revision
        guard let povID = session.narrative.state?.activePOVCharacterID,
              let page = session.narrative.state?.entityPages[povID],
              page.enabled else {
            return "全知"
        }
        return page.name
    }

    private var activePOVBinding: Binding<String?> {
        Binding(
            get: {
                _ = session.narrative.revision
                guard let povID = session.narrative.state?.activePOVCharacterID,
                      session.narrative.state?.entityPages[povID]?.enabled == true else {
                    return nil
                }
                return povID
            },
            set: { newID in
                session.narrative.setActivePOVCharacter(
                    newID
                )
                if let newID, let name = session.narrative.state?.entityPages[newID]?.name {
                    store.feedback.toast = "已切换视角：\(name)"
                } else {
                    store.feedback.toast = "已切换为全知视角"
                }
            }
        )
    }


    // MARK: - 输入区

    /// 顶栏标题：书名与当前模型；点开调整已配置服务商、模型与生成参数。
    var modelMenu: some View {
        Button {
            openSheet(.modelControl)
        } label: {
            titleLabel
        }
        .accessibilityLabel("当前模型 \(modelLabel)，点按切换")
        .disabled(controller.isBusy)
    }

    private var titleLabel: some View {
        VStack(spacing: 1) {
            Text(session.project.title)
                .font(Font.headline)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(modelLabel)
                .font(Font.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: Theme.Layout.navTitleMaxWidth)
    }

    private var configuredProviders: [ProviderSetting] {
        store.settings.providers.filter { store.credentials.isProviderConfigured($0) }
    }

    private func providerModelLabel(_ provider: ProviderSetting) -> String {
        let model = provider.resolvedModel
        let base = model.isEmpty ? provider.kind.displayName : model
        let capability = provider.thinkingCapability
        guard capability.isSupported else { return base }
        return "\(base) · \(capability.label(for: provider.effectiveThinkingLevel))"
    }

    private var modelLabel: String {
        if let provider = store.settings.activeProvider,
           store.credentials.isProviderConfigured(provider) {
            return providerModelLabel(provider)
        }
        return configuredProviders.isEmpty ? "未配置模型" : "选择模型"
    }

    @ViewBuilder
    var bottomBar: some View {
        VStack(spacing: 0) {
            if selectionMode {
                WriterSelectionBar(
                    totalCount: selectableMessageIDs.count,
                    selectedCount: selectedMessageIDs.count,
                    isBusy: controller.isBusy,
                    onToggleAll: {
                        selectedMessageIDs = WriterSelection.togglingAll(
                            current: selectedMessageIDs,
                            visible: selectableMessageIDs
                        )
                    },
                    onDelete: {
                        messageAction = .deleteSelected(selectedMessageIDs.count)
                    },
                    onDone: {
                        exitSelection()
                    }
                )
            } else {
                composerView
            }
        }
    }

    private var composerView: some View {
        WriterComposerBar(
            session: session,
            controller: controller,
            model: composer,
            onSend: { text in
                return controller.send(text, session: session, store: store)
            },
            onContinue: {
                startContinuation()
            },
            autoFocus: LaunchArguments.focusComposer
        )
        .sensoryFeedback(.impact(weight: .light), trigger: session.payload.messages.count) { _, _ in store.settings.hapticsEnabled }
        // 预算弹窗确认逻辑：用户指令与挂起状态由控制器统一管理调度。
        .alert("上下文预算不足", isPresented: budgetAlertBinding) {
            Button("裁剪正文末尾后重试") {
                controller.retryAfterTrimming(session: session, store: store)
            }
            Button("查看提示词回看") {
                controller.dismissBudget(.inspectPrompt, session: session)
                activeSheet = .snapshots
            }
            Button("取消", role: .cancel) {
                controller.dismissBudget(.cancel, session: session)
            }
        } message: {
            Text(controller.budgetAlert?.message ?? "模型上下文窗不足以同时预留输出和安全空间。")
        }
    }

    private var budgetAlertBinding: Binding<Bool> {
        Binding(
            get: { controller.budgetAlert != nil },
            set: { presented in
                guard !presented, controller.budgetAlert != nil else { return }
                controller.dismissBudget(.cancel, session: session)
            }
        )
    }

    // MARK: - 浮层与锚点

    func openPruneSheet(for message: ChatMessage) {
        dismissKeyboard()
        activeSheet = .pruneMessage(message)
    }

    func openSheet(_ sheet: WriterSheet) {
        dismissKeyboard()
        // 呈现全屏正文前初始化窗口编辑状态，避免全量正文提前加载。
        if sheet == .manuscript {
            session.beginWindowedEditing()
        }
        activeSheet = sheet
    }

    @ViewBuilder
    func sheetContent(for sheet: WriterSheet) -> some View {
        switch sheet {
        case .manuscript:
            manuscriptSheet
        case .materials:
            WriterMaterialsSheet(session: session)
        case .snapshots:
            RequestSnapshotsSheet(session: session)
        case .bodyRange:
            WriterBodyRangeSheet(session: session)
        case .sceneBoundary:
            sceneBoundarySheet
        case .styleLint:
            modalSheet { StyleLintCardView(session: session) }
        case .storyGraph:
            modalSheet { PlotTimelineView(session: session) }
        case .storyChoices:
            storyChoicesSheet
        case .modelControl:
            WriterModelQuickSheet()
        case .pruneMessage(let message):
            MessagePruneSummarySheet(session: session, message: message)
        }
    }

    private var manuscriptSheet: some View {
        ManuscriptReaderSheet(
            session: session,
            cursor: $cursorOffset,
            onCursorInteraction: { cursorPlaced = true }
        )
    }

    private var sceneBoundarySheet: some View {
        SceneBoundarySheet(
            session: session,
            cursorOffset: cursorOffset,
            cursorPlaced: cursorPlaced
        )
    }

    private var storyChoicesSheet: some View {
        StoryChoicesSheet(
            session: session,
            onFillInstruction: { instruction in
                composer.text = instruction
                session.payload.composerDraft = instruction
            },
            onSendInstruction: { instruction in
                dismissKeyboard()
                _ = controller.send(instruction, session: session, store: store)
            }
        )
    }

    private func modalSheet<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        NavigationStack {
            content()
                .toolbar { doneToolbarItem }
        }
    }

    @ToolbarContentBuilder
    private var doneToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("完成") { activeSheet = nil }
        }
    }

    /// 浮层关闭后的收尾。
    func sheetDidDismiss() {
        resolveCursorAfterSheet()
        // 提示词查看弹窗关闭后重新展示预算确认提示。
        controller.republishBudgetAlert()
    }

    /// 浮层关闭后补上光标：负数表示阅读页没有放过插入点，按末尾处理。
    private func resolveCursorAfterSheet() {
        if cursorOffset < 0 {
            cursorOffset = session.manuscriptLength
            cursorPlaced = false
        }
    }

    private func setAnchor() {
        let length = session.manuscriptLength
        let anchor = cursorPlaced ? min(max(cursorOffset, 0), length) : length
        dismissKeyboard()
        session.setContinuationAnchor(anchor)
        store.feedback.toast = "已在光标处放置续写锚"
    }

    private func clearAnchor() {
        dismissKeyboard()
        session.setContinuationAnchor(nil)
        store.feedback.toast = "已恢复从正文末尾续写"
    }

    var messageActionBinding: Binding<Bool> {
        Binding(
            get: { messageAction != nil },
            set: { if !$0 { messageAction = nil } }
        )
    }
}
