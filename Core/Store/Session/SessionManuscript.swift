import CoreModelKit
import CoreTextKit
import Foundation
import CoreNarrativeKit

extension ProjectSession {

    // MARK: - 正文

    private func bodyPageIndex(forUTF16Offset offset: Int) -> Int {
        guard bodyPageCount > 0 else {
            return max(0, offset / max(1, FileStore.bodyPageSize))
        }
        return FileStore.BodyMeta.pageIndex(
            forUTF16Offset: offset,
            pageStartOffsets: bodyPageStartOffsets,
            pageCount: bodyPageCount,
            pageSize: FileStore.bodyPageSize
        )
    }

    /// 章节扫描防抖并在后台执行，避免长文敲字时主线程正则卡顿。
    func updateManuscript(_ text: String) {
        let previousText = payload.manuscript
        payload.manuscript = text
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: text)
        bodyLoaded = true
        bodyDirty = true
        scheduleBodySave()
        scheduleChapterScan()
    }

    /// 正文前中段增删改写时同步平移/裁剪基于 UTF-16 偏移的锚点、场景边界与事件索引，防止偏移静默漂移。
    func adjustOffsetsForManuscriptEdit(
        oldText: String,
        newText: String,
        baseOffset: Int = 0
    ) {
        guard oldText != newText, !textHasPureTailAppend(oldText: oldText, newText: newText) else {
            return
        }
        let oldUTF16 = Array(oldText.utf16)
        let newUTF16 = Array(newText.utf16)
        let oldLen = oldUTF16.count
        let newLen = newUTF16.count
        let minLen = min(oldLen, newLen)

        var prefix = 0
        while prefix < minLen, oldUTF16[prefix] == newUTF16[prefix] {
            prefix += 1
        }
        if prefix < minLen {
            prefix = UTF16Boundary.alignBackward(prefix, in: oldUTF16)
        }

        var oldEnd = oldLen
        var newEnd = newLen
        while oldEnd > prefix, newEnd > prefix, oldUTF16[oldEnd - 1] == newUTF16[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        let oldEditLength = oldEnd - prefix
        let newEditLength = newEnd - prefix
        let delta = newEditLength - oldEditLength
        let globalPrefix = baseOffset + prefix
        let globalOldEnd = baseOffset + oldEnd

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
            anchor.pageIndex = bodyPageIndex(forUTF16Offset: anchor.utf16Start)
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

    /// 全屏编辑页关闭后，通知只读正文视图重新灌一次文字。
    ///
    /// `updateManuscript` 不递增 `manuscriptRevision`：编辑视图同样监听该属性，
    /// 逐字重置会导致 UITextView 光标位置丢失。故仅在退出编辑时递增版本。
    func noteManuscriptEdited() {
        manuscriptRevision += 1
    }

    /// 章节扫描的防抖调度任务，同步计算字数以避免界面重复统计全文。
    private func scheduleChapterScan() {
        scanChapters(
            source: payload.manuscript,
            delay: .milliseconds(1500),
            updatesCharacterCount: true,
            savesBodyAfter: true
        )
    }

    /// 补章节索引：只在章节仍为空、正文没变时写回。结果同样受代号保护。
    func scanChaptersIfNeeded(
        _ source: String,
        updatesCharacterCount: Bool = false
    ) {
        guard payload.chapters.isEmpty, !source.isEmpty else { return }
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        let snapshot = source
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) {
                ChapterScanner.scan(snapshot)
            }.value
            guard let self,
                  self.chapterScanGeneration == token,
                  self.payload.chapters.isEmpty,
                  self.payload.manuscript == snapshot
            else { return }
            self.payload.chapters = scanned
            if updatesCharacterCount {
                self.manuscriptCharacterCount = snapshot.count
            }
        }
    }

    /// 后台扫描并写回章节；`savesBodyAfter` 用于正文编辑防抖（章节存在 body.meta）。
    private func scanChapters(
        source: String,
        delay: Duration,
        updatesCharacterCount: Bool,
        savesBodyAfter: Bool
    ) {
        chapterScanTask?.cancel()
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        let snapshot = source
        chapterScanTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let result = await Task.detached(priority: .utility) {
                (ChapterScanner.scan(snapshot), snapshot.count)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.chapterScanGeneration == token,
                  self.payload.manuscript == snapshot
            else { return }
            self.payload.chapters = result.0
            if updatesCharacterCount {
                self.manuscriptCharacterCount = result.1
            }
            if savesBodyAfter {
                self.scheduleBodySave()
            }
        }
    }
    /// 在光标处插入文本（续写结果「插入到正文」用），每次插入记录凭据供 `undoLastBodyAppend()` 撤销。
    @discardableResult
    func insertIntoManuscript(_ text: String, at offset: Int) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        guard !isReadOnly, editorWindow == nil else {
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
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: updated)
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        rescanChapters()

        let receipt = BodyAppendReceipt(location: safe, text: text)
        payload.bodyAppendReceipts.append(receipt)
        // 凭据栈不必无限增长，保留最近 100 条足够撤销。
        if payload.bodyAppendReceipts.count > 100 {
            payload.bodyAppendReceipts.removeFirst(payload.bodyAppendReceipts.count - 100)
        }
        payload.lastBodyAppendUndo = nil
        scheduleSave()
        return receipt
    }

    /// 撤销最近一次「插入正文」。成功返回被撤销的凭据。
    @discardableResult
    func undoLastBodyAppend() -> BodyAppendReceipt? {
        loadManuscriptIfNeeded()
        guard !isReadOnly, editorWindow == nil else { return nil }
        guard let receipt = payload.bodyAppendReceipts.popLast() else { return nil }
        let ns = payload.manuscript as NSString
        let start = max(0, min(receipt.location, ns.length))
        let length = (receipt.text as NSString).length
        let safeLength = max(0, min(length, ns.length - start))
        // 仅在原始内容与位置严格匹配时执行移除，防止用户在插入区间编辑后误删。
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
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: updated)
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        rescanChapters()
        payload.lastBodyAppendUndo = receipt
        scheduleSave()
        return receipt
    }

    /// 追加到正文末尾，同样记录撤销凭据。
    ///
    /// 末尾追加需补充换行以分隔段落，避免与前序段落相连；
    /// 撤销凭据记录包含分隔符在内的完整增量，撤销时可完全还原。
    @discardableResult
    func appendToManuscript(_ text: String) -> BodyAppendReceipt {
        loadManuscriptIfNeeded()
        let paragraph = text.trimmingCharacters(in: .newlines)
        let body = payload.manuscript
        let separator: String
        if body.isEmpty || paragraph.isEmpty {
            separator = ""
        } else if body.hasSuffix("\n\n") {
            separator = ""
        } else if body.hasSuffix("\n") {
            separator = "\n"
        } else {
            separator = "\n\n"
        }
        let end = (body as NSString).length
        return insertIntoManuscript(separator + paragraph, at: end)
    }

    /// 整段替换正文（「导入正文」用）。同步重置阅读定位、窗口状态与叙事索引，避免落在旧文档偏移上。
    func replaceManuscript(_ text: String) {
        payload.manuscript = text
        editorWindow = nil
        bodyLoaded = true
        bodyDirty = true
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        payload.readerOffset = 0
        payload.readerBookmarkOffset = 0
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        if var workspace = narrative.state {
            workspace.anchorIndex = AnchorIndex()
            workspace.latestStyleLint = nil
            workspace.syncedManuscriptUTF16Offset = 0
            narrative.noteUpdated(workspace)
        }
        manuscriptRevision += 1
        rescanChapters()
        scheduleSave()
    }

    /// 外部整份替换 payload 后（例如导入覆盖后刷新会话）重算派生值。
    ///
    /// `payload` 是公开可写的值类型，直接赋值不会经过 `updateManuscript`；
    /// 这里补一次后台重算，避免字数/章节停留在旧值。
    func refreshDerivedValues() {
        // 正文还没按需加载时不做任何派生计算，避免把空串当成全文。
        guard bodyLoaded || !payload.manuscript.isEmpty else { return }
        // 章节已存在时跳过扫描：避免每次进入工作台触发全量正则扫描而产生性能开销。
        guard payload.chapters.isEmpty else { return }
        scanChaptersIfNeeded(payload.manuscript, updatesCharacterCount: true)
    }

    /// 覆盖导入后，把内存态整体换成磁盘上的新内容。
    ///
    /// 需整体重置会话状态：正文分页缓存、编辑器窗口、正文快照及未决保存
    /// 均需同步复位，防止后续的延迟保存覆盖磁盘上新导入的数据；
    /// 本方法不触发写盘，直接以磁盘最新数据为准。
    func replaceLoadedState(project: Project, fileStore: FileStore) {
        payloadSaveChannel.invalidateAndReset()
        chapterScanTask?.cancel()
        chapterScanTask = nil
        chapterScanGeneration &+= 1
        savesQuiesced = false
        nextSaveKind = .all
        isReadOnly = false
        bodyLoaded = false
        bodyDirty = false
        lastSavedManuscript = nil
        editorWindow = nil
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

        if let meta = fileStore.loadBodyMeta(project.id) {
            bodyBlocks = meta.blocks
            bodyPageCount = meta.pageCount
            bodyUTF16Length = meta.utf16Length
            bodyPageStartOffsets = meta.pageStartOffsets
            manuscriptCharacterCount = meta.characterCount
        } else {
            bodyBlocks = nil
            bodyPageCount = 0
            bodyPageStartOffsets = []
            bodyUTF16Length = (payload.manuscript as NSString).length
            manuscriptCharacterCount = payload.manuscript.count
        }
        manuscriptRevision += 1
    }

    /// 插入、撤销及导入后的章节重扫：置于后台执行，避免阻塞主线程响应。
    private func rescanChapters() {
        scanChapters(
            source: payload.manuscript,
            delay: .zero,
            updatesCharacterCount: true,
            savesBodyAfter: false
        )
    }

    /// 设置或取消续写锚点。
    ///
    /// 锚点是 UTF-16 偏移：续写时只把正文到锚点之前的部分发给模型，从锚点之后
    /// 接着写。传 nil、或传越界值，都等于恢复「从正文末尾续写」。
    func setContinuationAnchor(_ offset: Int?) {
        let length = manuscriptLength
        if let offset, offset >= 0, offset <= length {
            payload.continuationAnchor = offset
        } else {
            payload.continuationAnchor = nil
        }
        scheduleSave()
    }

    /// 设置或取消当前场次正文起点：仅将起点之后的新场正文放入活跃上下文窗口。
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

    func didApplyManuscriptRewrite(range: NSRange, replacement: String) {
        guard var workspace = narrative.state else { return }
        workspace.latestStyleLint = nil
        let knownEntities = workspace.currentState().entityPages.values.sorted { $0.id < $1.id }
        let pageIndex = bodyPageIndex(forUTF16Offset: range.location)
        AnchorExtractor.appendPage(
            replacement,
            pageIndex: pageIndex,
            baseUTF16Offset: range.location,
            knownEntities: knownEntities,
            to: &workspace.anchorIndex
        )
        narrative.noteUpdated(workspace)
    }
}
