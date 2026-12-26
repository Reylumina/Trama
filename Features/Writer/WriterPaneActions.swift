// 码字机消息菜单、正文插入撤销、回退分支、多选删除与正文导入导出动作。

import CoreModelKit
import SwiftUI
import UIKit

extension WriterPane {

    // MARK: - 上下文菜单

    func contextMenuSections(for message: ChatMessage) -> [[UIMenuElement]] {
        message.role == .user
            ? userMenuSections(for: message)
            : assistantMenuSections(for: message)
    }

    private func userMenuSections(for message: ChatMessage) -> [[UIMenuElement]] {
        let copyAction = UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in
            copyToClipboard(message.content)
        }
        let pruneActions = contextPruningMenuActions(for: message)
        let withdrawAction = UIAction(
            title: "撤回",
            image: UIImage(systemName: "arrow.uturn.backward"),
            attributes: .destructive
        ) { _ in
            withdrawUserMessage(message)
        }
        let deleteAction = UIAction(
            title: "删除消息",
            image: UIImage(systemName: "trash"),
            attributes: controller.isBusy ? [.destructive, .disabled] : .destructive
        ) { _ in
            messageAction = .deleteMessage(message)
        }
        return [[copyAction], pruneActions, [withdrawAction, deleteAction]]
    }

    private func assistantMenuSections(for message: ChatMessage) -> [[UIMenuElement]] {
        let isBusy = controller.isBusy
        var primary: [UIMenuElement] = [
            UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in
                copyToClipboard(message.content)
            },
            UIAction(title: "插入到光标处", image: UIImage(systemName: "text.insert")) { _ in
                insertIntoManuscript(message.content, sourceMessageID: message.id)
            },
            UIAction(title: "追加到正文末尾", image: UIImage(systemName: "text.append")) { _ in
                messageAction = .append(message)
            },
        ]
        if !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            primary.append(
                UIAction(
                    title: "提取设定",
                    image: UIImage(systemName: "person.text.rectangle"),
                    attributes: isBusy ? .disabled : []
                ) { _ in
                    extractEntities(from: message.content)
                }
            )
        }

        let pruneActions = contextPruningMenuActions(for: message)

        var secondary: [UIMenuElement] = [
            UIAction(
                title: "重新生成",
                image: UIImage(systemName: "arrow.clockwise"),
                attributes: isBusy ? .disabled : []
            ) { _ in
                controller.regenerate(messageID: message.id, session: session, store: store)
            },
            UIAction(
                title: "回退到此",
                image: UIImage(systemName: "arrow.uturn.backward"),
                attributes: isBusy ? .disabled : []
            ) { _ in
                messageAction = .rollback(message)
            },
        ]
        if message.variants.count > 1 {
            secondary.append(
                UIAction(title: "清理历史版本", image: UIImage(systemName: "archivebox")) { _ in
                    messageAction = .cleanup(message)
                }
            )
        }

        let deleteAction = UIAction(
            title: message.variants.count > 1 ? "删除当前版本" : "删除气泡",
            image: UIImage(systemName: "trash"),
            attributes: isBusy ? [.destructive, .disabled] : .destructive
        ) { _ in
            messageAction = .delete(message)
        }
        return [primary, pruneActions, secondary, [deleteAction]]
    }

    private func contextPruningMenuActions(for message: ChatMessage) -> [UIMenuElement] {
        let isBusy = controller.isBusy
        let disabled: UIMenuElement.Attributes = isBusy ? .disabled : []
        switch message.contextMode {
        case .normal:
            return [
                UIAction(
                    title: "折叠为摘要…",
                    image: UIImage(systemName: "arrow.down.right.and.arrow.up.left"),
                    attributes: disabled
                ) { _ in
                    openPruneSheet(for: message)
                },
                UIAction(
                    title: "不发给模型",
                    image: UIImage(systemName: "eye.slash"),
                    attributes: disabled
                ) { _ in
                    session.setMessageContextMode(.excluded, for: message.id)
                    store.feedback.toast = "已设为此条不发给模型"
                },
            ]
        case .summaryOnly:
            return [
                UIAction(
                    title: "编辑摘要…",
                    image: UIImage(systemName: "text.badge.checkmark"),
                    attributes: disabled
                ) { _ in
                    openPruneSheet(for: message)
                },
                UIAction(
                    title: "恢复发送原文",
                    image: UIImage(systemName: "arrow.uturn.backward.circle"),
                    attributes: disabled
                ) { _ in
                    session.setMessageContextMode(.normal, for: message.id)
                    store.feedback.toast = "已恢复发送原文"
                },
            ]
        case .excluded:
            return [
                UIAction(
                    title: "恢复发送原文",
                    image: UIImage(systemName: "eye"),
                    attributes: disabled
                ) { _ in
                    session.setMessageContextMode(.normal, for: message.id)
                    store.feedback.toast = "已恢复发送原文"
                },
            ]
        }
    }

    private func withdrawUserMessage(_ message: ChatMessage) {
        if controller.isBusy { controller.stop() }
        CommitCoordinator.cancelPendingSync(projectID: session.project.id)
        let previousDraft = composer.text
        let withdrawnText = message.content
        composer.text = withdrawnText
        session.payload.composerDraft = withdrawnText
        let index = session.payload.messages.firstIndex { $0.id == message.id }
        let removed = session.withdraw(from: message.id)
        let removedIDs = Set(removed.map(\.id))
        let removedUserContents = removed.filter { $0.role == .user }.map(\.content)
        let previousSnapshot = session.narrative.pruneStoryNodes(
            forMessageIDs: removedIDs,
            removedUserContents: removedUserContents
        )
        presentUndoPrompt("已撤销指令") {
            session.restore(removed, at: index)
            if let previousSnapshot {
                session.narrative.restoreStoryRollback(previousSnapshot)
            }
            guard composer.text == withdrawnText else { return }
            composer.text = previousDraft
            session.payload.composerDraft = previousDraft
        }
    }

    private func extractEntities(from text: String) {
        Task { @MainActor in
            do {
                let result = try await WorldViewSupport.refreshEntitiesFromText(
                    text,
                    session: session,
                    store: store
                )
                if result.added == 0 && result.updated == 0 {
                    store.feedback.toast = "未发现可更新的新设定"
                } else {
                    store.feedback.toast = "已提取设定：新增 \(result.added) 项，更新 \(result.updated) 项"
                }
            } catch {
                guard !error.isLLMCancellation else { return }
                store.feedback.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - 正文插入与撤销

    func startContinuation() {
        dismissKeyboard()
        controller.continueWriting(session: session, store: store)
    }

    func copyToClipboard(_ text: String) {
        guard !text.isEmpty else { return }
        WriterClipboard.copy(text)
        store.feedback.toast = "已复制"
    }

    func insertIntoManuscript(_ text: String, sourceMessageID: String? = nil) {
        guard !text.isEmpty else { return }
        dismissKeyboard()
        let length = session.manuscriptLength
        let base = cursorPlaced ? min(max(cursorOffset, 0), length) : length
        let block = paragraphSeparated(text, at: base)
        guard !block.isEmpty else { return }
        let receipt = session.insertIntoManuscript(block, at: base)
        cursorOffset = base + (block as NSString).length
        cursorPlaced = true
        registerCommittedBodyUndo(
            receipt: receipt,
            committedText: block,
            sourceMessageID: sourceMessageID,
            actionName: "插入正文",
            toastTitle: "已插入正文"
        )
    }

    /// 将应用级动作登记进系统撤销栈。
    @discardableResult
    func registerBodyUndo(
        _ receipt: BodyAppendReceipt,
        actionName: String,
        onUndo: (() -> Void)? = nil,
        onRedo: (() -> Void)? = nil
    ) -> WriterBodyUndoAction {
        let action = WriterBodyUndoAction(
            receipt: receipt,
            actionName: actionName,
            undoManager: undoManager,
            session: session,
            store: store,
            onUndo: onUndo,
            onRedo: onRedo
        )
        undoActions.append(action)
        action.registerInitialUndo()
        undoState.refresh()
        return action
    }

    private func registerCommittedBodyUndo(
        receipt: BodyAppendReceipt,
        committedText: String,
        sourceMessageID: String?,
        actionName: String,
        toastTitle: String
    ) {
        let commitReceipt = CommitCoordinator.commitAcceptedProse(
            committedText,
            sourceMessageID: sourceMessageID,
            insertionUTF16Offset: receipt.location,
            session: session,
            store: store
        )
        let action = registerBodyUndo(
            receipt,
            actionName: actionName,
            onUndo: {
                if let commitReceipt {
                    CommitCoordinator.undoCommit(commitReceipt, session: session)
                }
            },
            onRedo: {
                if let commitReceipt {
                    CommitCoordinator.redoCommit(commitReceipt, session: session)
                }
            }
        )
        presentUndoPrompt(toastTitle) {
            action.undoViaButton()
        }
    }

    /// 页面离开时注销所有撤销动作，避免跨项目误触发与悬挂引用。
    func discardUndoActions() {
        for action in undoActions {
            undoManager.removeAllActions(withTarget: action)
        }
        undoActions.removeAll()
    }

    /// 为插入文本补充段落分隔换行符。
    func paragraphSeparated(_ text: String, at offset: Int) -> String {
        let ns = session.manuscript as NSString
        var block = text.trimmingCharacters(in: .newlines)
        if offset > 0 {
            let start = max(0, offset - 2)
            let before = ns.substring(with: NSRange(location: start, length: offset - start))
            if !before.hasSuffix("\n\n") {
                block = (before.hasSuffix("\n") ? "\n" : "\n\n") + block
            }
        }
        let afterLength = min(2, ns.length - offset)
        if afterLength > 0 {
            let after = ns.substring(with: NSRange(location: offset, length: afterLength))
            if !after.hasPrefix("\n\n") {
                block += after.hasPrefix("\n") ? "\n" : "\n\n"
            }
        }
        return block
    }

    func dismissKeyboard() {
        composer.dismissRequest += 1
        KeyboardSupport.dismiss()
    }

    // MARK: - 消息动作与多选

    /// 回退操作：回滚当前助手回复及其前置用户指令，并将指令文本恢复至输入框。
    func performRollback(to target: ChatMessage) {
        let messages = session.payload.messages
        guard let index = messages.firstIndex(where: { $0.id == target.id }) else { return }

        if controller.isBusy { controller.stop() }
        CommitCoordinator.cancelPendingSync(projectID: session.project.id)

        var cutIndex = index
        var restoredInstruction = false
        if let userIndex = messages[..<index].lastIndex(where: { $0.role == .user }) {
            let instruction = messages[userIndex].content
            composer.text = instruction
            session.payload.composerDraft = instruction
            cutIndex = userIndex
            restoredInstruction = true
        }
        let removedSlice = Array(messages[cutIndex...])
        session.rollbackToMessage(messages[cutIndex].id)
        _ = session.narrative.pruneStoryNodes(
            forMessageIDs: Set(removedSlice.map(\.id)),
            removedUserContents: removedSlice.filter { $0.role == .user }.map(\.content)
        )
        store.feedback.showToast(
            restoredInstruction
                ? "已回退指令，指令已放回输入框"
                : "已删除此气泡及后续对话"
        )
    }

    func beginSelection(_ messageID: String) {
        guard !controller.isBusy else { return }
        dismissKeyboard()
        selectionMode = true
        selectedMessageIDs.insert(messageID)
    }

    func toggleSelection(_ messageID: String) {
        selectedMessageIDs.formSymmetricDifference([messageID])
    }

    func exitSelection() {
        selectionMode = false
        selectedMessageIDs.removeAll()
    }

    func performMessageAction(_ action: MessageAction) {
        messageAction = nil
        switch action {
        case .append(let message):
            dismissKeyboard()
            let receipt = session.appendToManuscript(message.content)
            cursorOffset = session.manuscriptLength
            cursorPlaced = true
            registerCommittedBodyUndo(
                receipt: receipt,
                committedText: receipt.text,
                sourceMessageID: message.id,
                actionName: "追加到正文",
                toastTitle: "已追加到正文"
            )
        case .rollback(let message):
            performRollback(to: message)
        case .cleanup(let message):
            session.keepOnlySelectedVariant(for: message.id)
            store.feedback.toast = "已清理历史版本"
        case .delete(let message):
            forceScrollToBottom = message.variants.count <= 1
            withAnimation(Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)) {
                session.deleteSelectedVariant(for: message.id)
            }
            store.feedback.toast = "已删除当前版本"
        case .deleteMessage(let message):
            forceScrollToBottom = true
            withAnimation(Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)) {
                session.deleteMessage(message.id)
            }
            store.feedback.toast = "已删除消息"
        case .deleteSelected:
            let ids = selectedMessageIDs
            guard !ids.isEmpty else { return }
            forceScrollToBottom = true
            exitSelection()
            withAnimation(Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)) {
                session.deleteMessages(ids)
            }
            store.feedback.toast = "已删除 \(ids.count) 条消息"
        case .clearAll:
            forceScrollToBottom = true
            withAnimation(Theme.motion(Theme.motionLayout, reduceMotion: reduceMotion)) {
                session.clearConversation()
            }
            store.feedback.toast = "已清空聊天记录"
        }
    }

    // MARK: - 导入导出正文

    func handleBodyImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            guard !settingsIsUserCancelled(error) else { return }
            store.feedback.errorMessage = "读取正文失败：\(error.localizedDescription)"
        case .success(let url):
            Task { @MainActor in
                do {
                    let text = try await Self.readBodyFile(from: url)
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        store.feedback.errorMessage = "这个文件没有正文内容。"
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                    pendingBodyImport = PendingBodyImport(
                        filename: url.lastPathComponent,
                        text: text
                    )
                } catch {
                    store.feedback.errorMessage = "读取正文失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private nonisolated static func readBodyFile(from url: URL) async throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        try TextFileCodec.validateExtension(url)
        let data = try SecurityScopedFileReader.read(
            url,
            maxBytes: TextFileCodec.maxImportBytes
        ) { _ in
            NSError(
                domain: "BodyImport",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "正文文件过大（超过 12 MB），无法导入。"]
            )
        }
        return try TextFileCodec.decode(data)
    }

    func performBodyImport(_ pending: PendingBodyImport) {
        dismissKeyboard()
        session.replaceManuscript(pending.text)
        session.narrative.resetSyncAfterBodyReplace()
        cursorOffset = 0
        cursorPlaced = false
        store.feedback.toast = "已导入正文，共 \(pending.text.count.formatted()) 字"
    }

    @MainActor
    func prepareBodyExport() {
        let title = session.project.title
        let files = store.fileStore
        Task { @MainActor in
            let plain = await TextFileCodec.loadExport(session: session, files: files, format: .plainText)
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                store.feedback.errorMessage = "当前作品暂无可导出的正文。"
                return
            }
            bodyExportDocument = PlainTextFileDocument(text: plain)
            bodyExportFilename = TextFileCodec.exportFilename(title: title)
            isExportingBody = true
        }
    }
}
