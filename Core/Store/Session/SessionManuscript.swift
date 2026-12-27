import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation

extension ProjectSession {

    // MARK: - 正文编辑与锚点维护

    func updateManuscript(
        _ text: String,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        manuscriptDoc.updateManuscript(
            text,
            editedRange: editedRange,
            replacementUTF16Length: replacementUTF16Length
        )
    }

    /// 正文前中段增删改写时同步平移/裁剪基于 UTF-16 偏移的锚点、场景边界与事件索引。
    func adjustOffsetsForManuscriptEdit(
        oldText: String,
        newText: String,
        baseOffset: Int = 0,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        let editRange: NSRange
        let newEditLength: Int
        if let editedRange {
            editRange = editedRange
            newEditLength = replacementUTF16Length
        } else {
            guard oldText != newText, !textHasPureTailAppend(oldText: oldText, newText: newText) else {
                return
            }
            guard let diff = ManuscriptDocument.utf16EditDiff(oldText: oldText, newText: newText) else { return }
            editRange = diff.range
            newEditLength = diff.replacementLength
        }

        let oldEditLength = editRange.length
        guard oldEditLength > 0 || newEditLength > 0 else { return }
        let delta = newEditLength - oldEditLength
        let globalPrefix = baseOffset + editRange.location
        let globalOldEnd = globalPrefix + oldEditLength

        func shift(_ offset: Int) -> Int {
            if offset >= globalOldEnd {
                return max(0, offset + delta)
            }
            if offset > globalPrefix {
                return globalPrefix
            }
            return offset
        }

        if let anchor = payload.continuationAnchor, anchor > globalPrefix {
            payload.continuationAnchor = shift(anchor)
        }
        if let boundary = payload.sceneBoundaryOffset, boundary > globalPrefix {
            payload.sceneBoundaryOffset = shift(boundary)
        }

        guard var workspace = narrative.state else { return }
        var workspaceChanged = false

        if workspace.syncedManuscriptUTF16Offset > globalPrefix {
            workspace.syncedManuscriptUTF16Offset = shift(workspace.syncedManuscriptUTF16Offset)
            workspaceChanged = true
        }

        var updatedNodes = workspace.storyGraph.nodes
        var nodesChanged = false
        for (nodeID, var node) in updatedNodes {
            guard var anchor = node.manuscriptAnchor, anchor.utf16Start > globalPrefix else { continue }
            anchor.utf16Start = shift(anchor.utf16Start)
            anchor.pageIndex = manuscriptDoc.pageIndex(forUTF16Offset: anchor.utf16Start)
            node.manuscriptAnchor = anchor
            updatedNodes[nodeID] = node
            nodesChanged = true
        }
        if nodesChanged {
            workspace.storyGraph.nodes = updatedNodes
            workspaceChanged = true
        }

        if !workspace.anchorIndex.anchors.isEmpty {
            workspace.anchorIndex.adjustForEdit(
                range: NSRange(location: globalPrefix, length: oldEditLength),
                replacementUTF16Length: newEditLength,
                updatedText: baseOffset == 0 ? newText : "",
                knownEntities: Array(workspace.currentState().entityPages.values)
            )
            workspaceChanged = true
        }

        if workspaceChanged {
            narrative.noteUpdated(workspace)
        }
    }

    private func textHasPureTailAppend(oldText: String, newText: String) -> Bool {
        !oldText.isEmpty && newText.count >= oldText.count && newText.hasPrefix(oldText)
    }

    /// 在光标处插入文本（续写结果「插入到正文」用），每次插入记录凭据供 `undoLastBodyAppend()` 撤销。
    @discardableResult
    func insertIntoManuscript(_ text: String, at offset: Int) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        guard !isReadOnly, !manuscriptDoc.isWindowEditing else {
            return BodyAppendReceipt(location: max(0, offset), text: "")
        }
        let previousText = payload.manuscript
        let ns = previousText as NSString
        let safe = max(0, min(offset, ns.length))
        let updated = ns.replacingCharacters(
            in: NSRange(location: safe, length: 0),
            with: text
        )
        payload.manuscript = updated
        let insertedUTF16 = (text as NSString).length
        adjustOffsetsForManuscriptEdit(
            oldText: previousText,
            newText: updated,
            baseOffset: 0,
            editedRange: NSRange(location: safe, length: 0),
            replacementUTF16Length: insertedUTF16
        )
        manuscriptDoc.markFullLoadedAndDirty(rescan: true)

        let receipt = BodyAppendReceipt(location: safe, text: text)
        recordBodyAppendReceipt(receipt)
        scheduleSave()
        return receipt
    }

    /// 撤销最近一次「插入正文」。窗口模式下凭据落在当前窗口内时原地撤销，不坍缩窗口。
    @discardableResult
    func undoLastBodyAppend() -> BodyAppendReceipt? {
        guard !isReadOnly else { return nil }
        guard let receipt = payload.bodyAppendReceipts.popLast() else { return nil }
        if let handledInWindow = manuscriptDoc.undoReceiptPreservingWindow(receipt) {
            if handledInWindow {
                scheduleSave()
                return receipt
            }
        }
        loadManuscriptIfNeeded()
        guard !isReadOnly, !manuscriptDoc.isWindowEditing else {
            payload.bodyAppendReceipts.append(receipt)
            return nil
        }
        let ns = payload.manuscript as NSString
        let start = max(0, min(receipt.location, ns.length))
        let length = (receipt.text as NSString).length
        let safeLength = max(0, min(length, ns.length - start))
        let current = ns.substring(with: NSRange(location: start, length: safeLength))
        guard current == receipt.text else {
            payload.bodyAppendReceipts.append(receipt)
            return nil
        }
        let previousText = payload.manuscript
        let updated = ns.replacingCharacters(
            in: NSRange(location: start, length: safeLength),
            with: ""
        )
        payload.manuscript = updated
        adjustOffsetsForManuscriptEdit(
            oldText: previousText,
            newText: updated,
            baseOffset: 0,
            editedRange: NSRange(location: start, length: safeLength),
            replacementUTF16Length: 0
        )
        manuscriptDoc.markFullLoadedAndDirty(rescan: true)
        scheduleSave()
        return receipt
    }

    /// 追加到正文末尾：已处于尾部窗口编辑态时原地追加，不再坍缩编辑器窗口。
    @discardableResult
    func appendToManuscript(_ text: String) -> BodyAppendReceipt {
        if let receipt = manuscriptDoc.appendTextPreservingWindow(text) {
            recordBodyAppendReceipt(receipt)
            scheduleSave()
            return receipt
        }
        loadManuscriptIfNeeded()
        let paragraph = text.trimmingCharacters(in: .newlines)
        let body = payload.manuscript
        let separator = ManuscriptDocument.paragraphSeparator(for: body, paragraph: paragraph)
        let end = (body as NSString).length
        return insertIntoManuscript(separator + paragraph, at: end)
    }

    private func recordBodyAppendReceipt(_ receipt: BodyAppendReceipt) {
        payload.bodyAppendReceipts.append(receipt)
        if payload.bodyAppendReceipts.count > 100 {
            payload.bodyAppendReceipts.removeFirst(payload.bodyAppendReceipts.count - 100)
        }
    }

    /// 整段替换正文（「导入正文」用）。同步重置阅读定位、窗口状态与叙事索引。
    func replaceManuscript(_ text: String) {
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        narrative.updateStyleLint(nil)
        if var workspace = narrative.state {
            workspace.anchorIndex = AnchorIndex()
            workspace.syncedManuscriptUTF16Offset = 0
            narrative.noteUpdated(workspace)
        }
        manuscriptDoc.prepareForFullReplacement(with: text)
        scheduleSave()
    }

    /// 覆盖导入后，把内存态整体换成磁盘上的新内容。
    func replaceLoadedState(project: Project, fileStore: FileStore) {
        payloadSaveChannel.invalidateAndReset()
        savesQuiesced = false
        nextSaveKind = .all
        isReadOnly = false
        isDirty = false

        self.project = project
        switch fileStore.loadPayloadResult(project.id) {
        case .loaded(let loaded):
            payload = loaded
        case .missing:
            payload = ProjectPayload()
        case .corrupted, .keyUnavailable:
            payload = ProjectPayload()
            isReadOnly = true
        }
        narrative.reloadAfterImport(using: fileStore)
        conversation.reload(
            from: payload,
            requestSnapshots: fileStore.loadRequestSnapshots(project.id)
        )
        manuscriptDoc.resetAfterImport(
            manuscript: payload.manuscript,
            meta: fileStore.loadBodyMeta(project.id)
        )
    }

    func setContinuationAnchor(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            payload.continuationAnchor = offset
        } else {
            payload.continuationAnchor = nil
        }
        scheduleSave()
    }

    func setSceneBoundaryOffset(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            payload.sceneBoundaryOffset = offset
        } else {
            payload.sceneBoundaryOffset = nil
        }
        scheduleSave()
    }

    // MARK: - 选区改写钩子

    func buildRewritePromptMessages(
        range: NSRange,
        selectedText: String,
        instruction: String,
        settings: AppSettings
    ) -> [LLMMessage] {
        ContextOrchestrator.buildRewritePrompt(
            workspace: narrative.state,
            manuscript: manuscript,
            range: range,
            selection: selectedText,
            instruction: instruction,
            settings: settings
        )
    }

    func applyManuscriptRewrite(range: NSRange, replacement: String) -> Int? {
        let ns = manuscript as NSString
        guard range.location >= 0,
              range.length >= 0,
              range.location + range.length <= ns.length
        else { return nil }

        let updated = ns.replacingCharacters(in: range, with: replacement)
        let replacementLength = (replacement as NSString).length
        updateManuscript(updated, editedRange: range, replacementUTF16Length: replacementLength)
        narrative.updateStyleLint(nil)
        if var workspace = narrative.state {
            let knownEntities = workspace.currentState().entityPages.values.sorted { $0.id < $1.id }
            let pageIndex = manuscriptDoc.pageIndex(forUTF16Offset: range.location)
            AnchorExtractor.appendPage(
                replacement,
                pageIndex: pageIndex,
                baseUTF16Offset: range.location,
                knownEntities: knownEntities,
                to: &workspace.anchorIndex
            )
            narrative.noteUpdated(workspace)
        }
        noteManuscriptEdited()
        saveNow()
        return range.location + replacementLength
    }
}
