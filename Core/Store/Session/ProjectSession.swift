import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Observation

/// 单个书项目的编辑态。
///
/// 通过组合持有 `manuscriptDoc`（正文缓冲、分页、窗口与章节）、`conversation`（对话/草稿/请求快照）、
/// `streaming`（流式执行引擎与后台租约）与 `narrative`（叙事状态与持久化）。
@MainActor
@Observable
final class ProjectSession {
    var project: Project
    /// 当前选中的正文锚点：续写从这里之后开始。nil 表示从正文末尾续写。
    var continuationAnchor: Int?
    /// 本场正文起始位置（UTF-16 偏移）：设置后仅发送该位置之后的正文，前文改由摘要与档案承接。
    var sceneBoundaryOffset: Int?
    /// 「插入正文」的凭据栈，用于撤销。
    var bodyAppendReceipts: [BodyAppendReceipt]
    /// 续写时发送整篇正文还是仅发送末尾片段。
    var bodyPromptSendWhole: Bool
    /// 仅发送末尾正文时截取的码点上限。
    var bodyPromptTailCodePoints: Int
    /// 本书启用的宇宙条目 ID 列表。
    var enabledUniverseEntryIDs: [String]

    let manuscriptDoc: ManuscriptDocument
    let conversation: ConversationStore
    let streaming: StreamingRunEngine
    /// 独立叙事协调器，负责叙事状态、防抖落盘与增量 BM25 索引。
    @ObservationIgnored var narrative: NarrativeCoordinator!
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    var isReadOnly = false {
        didSet {
            manuscriptDoc.isReadOnly = isReadOnly
        }
    }

    let store: FileStore
    typealias SaveKind = ProjectSessionPersistence.SaveKind
    private typealias FlushWriteResult = ProjectSessionPersistence.FlushWriteResult

    /// 防抖窗口：正文实时保存，2 秒足以合并连续输入。
    @ObservationIgnored let payloadSaveChannel = DebouncedSaveChannel<SaveKind>(debounceInterval: .seconds(2))
    var isPayloadSaveInFlight: Bool { payloadSaveChannel.isInFlight }
    /// 导入覆盖磁盘内容期间暂停所有保存。
    @ObservationIgnored var savesQuiesced = false
    /// 下一次落盘的范围；打字默认只写正文。
    @ObservationIgnored var nextSaveKind: SaveKind = .all
    @ObservationIgnored private var lastFlushFailed = false

    /// 落盘失败时通知外层。
    @ObservationIgnored var onSaveError: ((String) -> Void)?

    // MARK: - 便捷只读/转发入口（单一真相源在组合对象内）

    var chapters: [Chapter] { manuscriptDoc.chapters }
    var manuscriptRevision: Int { manuscriptDoc.manuscriptRevision }
    var manuscriptCharacterCount: Int { manuscriptDoc.manuscriptCharacterCount }
    var bodyLoaded: Bool { manuscriptDoc.bodyLoaded }
    var bodyDirty: Bool { manuscriptDoc.bodyDirty }
    var bodyBlocks: [BodyBlock]? { manuscriptDoc.bodyBlocks }
    var bodyPageCount: Int { manuscriptDoc.bodyPageCount }
    var bodyUTF16Length: Int { manuscriptDoc.bodyUTF16Length }
    var bodyPageStartOffsets: [Int] { manuscriptDoc.bodyPageStartOffsets }
    var isWindowEditing: Bool { manuscriptDoc.isWindowEditing }
    var editorWindowStart: Int { manuscriptDoc.editorWindowStart }
    var editorText: String { manuscriptDoc.editorText }
    var editorLength: Int { manuscriptDoc.editorLength }
    var canReadByPage: Bool { !isPayloadSaveInFlight && manuscriptDoc.canReadByPage }
    var manuscript: String { manuscriptDoc.manuscript }
    var manuscriptLength: Int { manuscriptDoc.manuscriptLength }
    var manuscriptUTF16Length: Int { manuscriptDoc.manuscriptUTF16Length }

    func editorLocalCursor(_ global: Int) -> Int { manuscriptDoc.editorLocalCursor(global) }
    func editorGlobalCursor(_ local: Int) -> Int { manuscriptDoc.editorGlobalCursor(local) }
    func pageStartOffset(for pageIndex: Int) -> Int { manuscriptDoc.pageStartOffset(for: pageIndex) }
    func bodyPage(_ index: Int) -> String? { manuscriptDoc.bodyPage(index) }
    func beginWindowedEditing() { manuscriptDoc.beginWindowedEditing() }
    func updateEditorText(_ text: String, editedRange: NSRange? = nil, replacementUTF16Length: Int = 0) {
        manuscriptDoc.updateEditorText(text, editedRange: editedRange, replacementUTF16Length: replacementUTF16Length)
    }
    func reloadEditorWindow(containing offset: Int) { manuscriptDoc.reloadEditorWindow(containing: offset) }
    func finishWindowEditing() { manuscriptDoc.finishWindowEditing() }
    func loadManuscriptIfNeeded() { manuscriptDoc.loadManuscriptIfNeeded() }
    func readManuscriptTail(maxUTF16: Int) -> String { manuscriptDoc.readManuscriptTail(maxUTF16: maxUTF16) }
    func readManuscriptPageSlices(fromUTF16 startOffset: Int) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        manuscriptDoc.readManuscriptPageSlices(fromUTF16: startOffset)
    }
    func noteManuscriptEdited() { manuscriptDoc.noteManuscriptEdited() }
    func refreshDerivedValues() { manuscriptDoc.refreshDerivedValues() }
    func scanChaptersIfNeeded(_ source: String, updatesCharacterCount: Bool = false) {
        manuscriptDoc.scanChaptersIfNeeded(source, updatesCharacterCount: updatesCharacterCount)
    }

    init(
        project: Project,
        payload: ProjectPayload,
        store: FileStore,
        readOnly: Bool = false,
        hasPreloadedBodyMeta: Bool = false,
        preloadedBodyMeta: FileStore.BodyMeta? = nil,
        preloadedSnapshots: [RequestSnapshot]? = nil,
        preloadedNarrative: NarrativeCoordinator.PreloadedState? = nil
    ) {
        var initialProject = project
        var initialPayload = payload
        // 若上次进程在生成中途异常退出：将断点状态转换为明确的中断标记。
        _ = initialPayload.recoverInterruptedGeneration()

        // 后台打开时直接复用预读的 body.meta，避免主线程二次解密。
        let meta = hasPreloadedBodyMeta ? preloadedBodyMeta : store.loadBodyMeta(project.id)
        if initialPayload.manuscript.isEmpty, let meta {
            initialProject.bodyCharacterCount = meta.characterCount
            initialProject.bodyUTF16Length = meta.utf16Length
        }

        self.project = initialProject
        self.continuationAnchor = initialPayload.continuationAnchor
        self.sceneBoundaryOffset = initialPayload.sceneBoundaryOffset
        self.bodyAppendReceipts = initialPayload.bodyAppendReceipts
        self.bodyPromptSendWhole = initialPayload.bodyPromptSendWhole
        self.bodyPromptTailCodePoints = initialPayload.bodyPromptTailCodePoints
        self.enabledUniverseEntryIDs = initialPayload.enabledUniverseEntryIDs
        self.store = store
        self.isReadOnly = readOnly

        self.manuscriptDoc = ManuscriptDocument(
            projectID: project.id,
            projectTitle: initialProject.title,
            store: store,
            initialManuscript: initialPayload.manuscript,
            initialChapters: initialPayload.chapters,
            projectBodyCharacterCount: initialProject.bodyCharacterCount,
            projectBodyUTF16Length: initialProject.bodyUTF16Length,
            meta: meta,
            isReadOnly: readOnly
        )
        self.conversation = ConversationStore(
            messages: initialPayload.messages,
            composerDraft: initialPayload.composerDraft,
            generatingMessageID: initialPayload.generatingMessageID,
            interruptedMessageIDs: initialPayload.interruptedMessageIDs ?? [],
            requestSnapshots: preloadedSnapshots ?? store.loadRequestSnapshots(project.id)
        )
        self.streaming = StreamingRunEngine()

        self.narrative = NarrativeCoordinator(
            projectID: project.id,
            fileStore: store,
            isReadOnly: { [weak self] in self?.isReadOnly ?? true },
            isSavesQuiesced: { [weak self] in self?.savesQuiesced ?? true },
            saveGeneration: { [weak self] in self?.payloadSaveChannel.generation ?? -1 },
            preloaded: preloadedNarrative
        )
        self.narrative.onSaveError = { [weak self] message in
            self?.onSaveError?(message)
        }

        wireComposedCollaborators()

        if manuscriptDoc.chapters.isEmpty, !initialPayload.manuscript.isEmpty {
            manuscriptDoc.scanChaptersIfNeeded(initialPayload.manuscript)
        }
    }

    private func wireComposedCollaborators() {
        manuscriptDoc.onRequestBodySave = { [weak self] in self?.scheduleBodySave() }
        manuscriptDoc.onAdjustOffsets = { [weak self] oldText, newText, baseOffset, editedRange, replacementLength in
            self?.adjustOffsetsForManuscriptEdit(
                oldText: oldText,
                newText: newText,
                baseOffset: baseOffset,
                editedRange: editedRange,
                replacementUTF16Length: replacementLength
            )
        }
        manuscriptDoc.onReadOnlyTriggered = { [weak self] message in
            self?.isReadOnly = true
            self?.onSaveError?(message)
        }

        conversation.onScheduleSave = { [weak self] in self?.scheduleSave() }
        conversation.onInvalidateReFoldBoundary = { [weak self] turnIndex in
            self?.narrative.invalidateReFoldBoundary(fromTurnIndex: turnIndex)
        }

        streaming.bind(
            conversation: conversation,
            scheduleCheckpoint: { [weak self] in self?.scheduleGenerationCheckpoint() },
            saveNow: { [weak self] in self?.saveNow() },
            saveNowAndWait: { [weak self] in await self?.saveNowAndWait() }
        )
    }

    /// 从组合对象装配 `ProjectPayload` 传输对象，不触发正文延迟解密。
    func makePayloadSnapshot() -> ProjectPayload {
        ProjectPayload(
            manuscript: manuscriptDoc.loadedManuscript,
            chapters: manuscriptDoc.chapters,
            messages: conversation.messages,
            continuationAnchor: continuationAnchor,
            sceneBoundaryOffset: sceneBoundaryOffset,
            bodyPromptSendWhole: bodyPromptSendWhole,
            bodyPromptTailCodePoints: bodyPromptTailCodePoints,
            enabledUniverseEntryIDs: enabledUniverseEntryIDs,
            composerDraft: conversation.composerDraft,
            bodyAppendReceipts: bodyAppendReceipts,
            generatingMessageID: conversation.generatingMessageID,
            interruptedMessageIDs: conversation.interruptedMessageIDs.isEmpty ? nil : conversation.interruptedMessageIDs
        )
    }

    // MARK: - 重置本书状态

    /// 重置本书状态：保留正文与章节，清空档案、剧情、语料、对话记录与定位锚点。
    func resetBookState(now: Date = Date()) {
        guard !isReadOnly else { return }
        narrative.resetForBookClear(now: now)
        conversation.resetForBookClear()
        continuationAnchor = nil
        sceneBoundaryOffset = nil
        bodyAppendReceipts = []
        PreferencesStore.shared.clearReaderState(projectID: project.id)
        try? narrative.saveNow()
        saveNow()
    }

    // MARK: - 落盘

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    /// 请求只保存正文/章节；若已有全量保存待执行，不会被降级成只写正文。
    func scheduleBodySave() {
        guard !isReadOnly, !savesQuiesced else { return }
        scheduleSaveTask()
    }

    /// 生成期检查点：只重写 payload.json 里新收的增量与生成标记。
    func scheduleGenerationCheckpoint() {
        guard !isReadOnly, !savesQuiesced else { return }
        if nextSaveKind == .all || manuscriptDoc.bodyDirty || manuscriptDoc.isWindowEditing {
            nextSaveKind = .all
        } else {
            nextSaveKind = .payloadOnly
        }
        scheduleSaveTask()
    }

    private func scheduleSaveTask() {
        guard !savesQuiesced else { return }
        isDirty = true
        payloadSaveChannel.schedule { [weak self] in
            self?.flushSave()
        }
    }

    func saveNow() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        flushSave()
    }

    /// 落盘并等写盘真正结束。
    func saveNowAndWait() async {
        guard !isReadOnly, !savesQuiesced else { return }
        lastFlushFailed = false
        nextSaveKind = .all
        flushSave()
        while payloadSaveChannel.isInFlight || payloadSaveChannel.queued != nil {
            await payloadSaveChannel.waitForCompletion()
            if lastFlushFailed { break }
            if !payloadSaveChannel.isInFlight, payloadSaveChannel.queued != nil {
                nextSaveKind = .all
                flushSave()
            }
        }
        await narrative.saveNowAndWait()
    }

    /// 取消未执行的保存并推进写入令牌，阻止在途写盘覆盖回收站或删除操作。
    func invalidatePendingSaves() {
        savesQuiesced = true
        payloadSaveChannel.invalidateAndReset()
        narrative.saveChannel.invalidateAndReset()
        manuscriptDoc.isSaveInFlight = false
        isDirty = false
        ProjectPersistenceRuntime.advanceWriteToken(for: project.id)
    }

    /// 取消与当前会话关联的流式生成与后台叙事同步任务。
    func cancelBackgroundWork() {
        streaming.stop()
        CommitCoordinator.cancelPendingSync(projectID: project.id)
    }

    /// 导入覆盖同名书前调用：取消挂起保存，等待进行中的写盘完成。
    func quiesceSaves() async {
        payloadSaveChannel.cancelDebounce()
        narrative.saveChannel.cancelDebounce()
        payloadSaveChannel.clearQueued()
        narrative.saveChannel.clearQueued()
        savesQuiesced = true
        while payloadSaveChannel.isInFlight || narrative.saveChannel.isInFlight {
            await payloadSaveChannel.waitForCompletion()
            await narrative.saveChannel.waitForCompletion()
        }
        if !isReadOnly, isDirty {
            nextSaveKind = .all
            flushSave(bypassQuiesce: true)
        }
        if !isReadOnly, !narrative.isCorrupted, narrative.hasUnsavedState {
            narrative.flushSave(bypassQuiesce: true)
        }
        while payloadSaveChannel.isInFlight || narrative.saveChannel.isInFlight {
            await payloadSaveChannel.waitForCompletion()
            await narrative.saveChannel.waitForCompletion()
        }
        payloadSaveChannel.clearQueued()
        narrative.saveChannel.clearQueued()
        nextSaveKind = .bodyOnly
        isDirty = false
    }

    func resumeSaving() {
        savesQuiesced = false
    }

    private static func merge(_ lhs: SaveKind?, _ rhs: SaveKind) -> SaveKind {
        guard let lhs else { return rhs }
        return ProjectSessionPersistence.merge(lhs, rhs)
    }

    private func flushSave(bypassQuiesce: Bool = false) {
        guard !isReadOnly, (!savesQuiesced || bypassQuiesce) else { return }
        payloadSaveChannel.cancelDebounce()

        let kind = nextSaveKind
        nextSaveKind = .bodyOnly

        guard !payloadSaveChannel.isInFlight else {
            payloadSaveChannel.enqueue(kind, merge: Self.merge)
            return
        }
        let generation = payloadSaveChannel.beginInFlight()
        manuscriptDoc.isSaveInFlight = true

        let bodySave = manuscriptDoc.beginSaveSnapshot(payloadOnly: kind == .payloadOnly)
        let hadSnapshotsDirty = conversation.snapshotsDirty
        let snapshotsToSave: [RequestSnapshot]? = hadSnapshotsDirty ? conversation.requestSnapshots : nil
        if hadSnapshotsDirty {
            conversation.snapshotsDirty = false
        }

        project.updatedAt = Date()
        project.revision += 1
        let baseProjectSnapshot = project
        let payloadSnapshot = makePayloadSnapshot()
        let store = self.store
        let projectID = baseProjectSnapshot.id
        let writeToken = ProjectPersistenceRuntime.currentWriteToken(for: projectID)

        Task(priority: .utility) { [weak self] in
            let writeResult: FlushWriteResult
            do {
                writeResult = try await ProjectPersistenceRuntime.runtime(for: projectID).performIO {
                    guard ProjectPersistenceRuntime.isCurrentWriteToken(writeToken, for: projectID) else {
                        return FlushWriteResult(savedBody: false, skipped: true)
                    }
                    return ProjectSessionPersistence.performDiskWrite(
                        store: store,
                        kind: kind,
                        baseProject: baseProjectSnapshot,
                        chapters: payloadSnapshot.chapters,
                        payloadSnapshot: payloadSnapshot,
                        stripManuscript: { if !$0.manuscript.isEmpty { $0.manuscript = "" } },
                        snapshotsToSave: snapshotsToSave,
                        windowSnapshot: bodySave.window,
                        bodySnapshot: bodySave.body,
                        previousManuscript: bodySave.previousManuscript,
                        previousPageStartOffsets: bodySave.previousPageStartOffsets,
                        previousPageCount: bodySave.previousPageCount,
                        hasPersistedBodyPages: bodySave.hasPersistedBodyPages
                    )
                }
            } catch {
                var failed = FlushWriteResult(savedBody: false)
                failed.record(error)
                writeResult = failed
            }
            self?.finishFlushSave(
                kind: kind,
                writeResult: writeResult,
                bodySnapshot: bodySave.body,
                hadBodyDirty: bodySave.hadBodyDirty,
                hadSnapshotsDirty: hadSnapshotsDirty,
                generation: generation
            )
        }
    }

    private func finishFlushSave(
        kind: SaveKind,
        writeResult: FlushWriteResult,
        bodySnapshot: String?,
        hadBodyDirty: Bool,
        hadSnapshotsDirty: Bool,
        generation: Int
    ) {
        guard payloadSaveChannel.generation == generation else { return }
        manuscriptDoc.isSaveInFlight = false
        if writeResult.skipped {
            payloadSaveChannel.endInFlight()
            return
        }
        if let chars = writeResult.computedBodyChars, let utf16 = writeResult.computedBodyUTF16 {
            project.bodyCharacterCount = chars
            project.bodyUTF16Length = utf16
        }
        manuscriptDoc.applySaveResult(
            savedBody: writeResult.savedBody,
            bodySnapshot: bodySnapshot,
            savedMeta: writeResult.savedMeta,
            failed: writeResult.firstError != nil,
            hadBodyDirty: hadBodyDirty
        )
        lastFlushFailed = writeResult.firstError != nil
        payloadSaveChannel.endInFlight()
        if let firstError = writeResult.firstError {
            if hadSnapshotsDirty { conversation.snapshotsDirty = true }
            nextSaveKind = Self.merge(nextSaveKind, kind)
            if let queued = payloadSaveChannel.takeQueued() {
                nextSaveKind = Self.merge(nextSaveKind, queued)
            }
            isDirty = true
            onSaveError?("保存失败：\(firstError.localizedDescription)")
            return
        }
        if savesQuiesced {
            let hadQueued = payloadSaveChannel.takeQueued() != nil
            isDirty = hadQueued
        } else if let queued = payloadSaveChannel.takeQueued() {
            nextSaveKind = Self.merge(nextSaveKind, queued)
            flushSave()
        } else {
            isDirty = payloadSaveChannel.hasPendingTask || manuscriptDoc.bodyDirty
        }
    }
}

extension ProjectSession: ManagedProjectSession {
    var hasPendingAuxSave: Bool { narrative.hasPendingSave || conversation.snapshotsDirty }
    var isStreaming: Bool { streaming.isGenerating }
    func flushPendingStreamDelta() { streaming.checkpoint() }
}

extension ProjectSession {
    /// 跨线程分页读取正文切片（优先逐页加载加密分页），供 BM25 索引与正文检索复用。
    nonisolated static func loadManuscriptPages(
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false
    ) -> [String] {
        if !forceFallbackText, canReadByPage, bodyPageCount > 0 {
            return (0..<bodyPageCount).compactMap { fileStore.loadBodyPage(projectID, index: $0) }
        }
        let source = fallbackManuscript ?? ""
        guard !source.isEmpty else { return [] }
        let ns = source as NSString
        return FileStore.pageRanges(source).map { ns.substring(with: $0) }
    }

    /// 跨线程增量同步 BM25F 索引，支持取消检查。
    nonisolated static func syncBM25Index(
        _ base: ManuscriptIndex.IncrementalBM25Index,
        projectID: String,
        canReadByPage: Bool,
        bodyPageCount: Int,
        fileStore: FileStore,
        fallbackManuscript: String?,
        forceFallbackText: Bool = false,
        domainTerms: Set<String> = []
    ) throws -> ManuscriptIndex.IncrementalBM25Index {
        var index = base
        try Task.checkCancellation()
        let pages = loadManuscriptPages(
            projectID: projectID,
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            fileStore: fileStore,
            fallbackManuscript: fallbackManuscript,
            forceFallbackText: forceFallbackText
        )
        var offset = 0
        for (pageIndex, page) in pages.enumerated() {
            try Task.checkCancellation()
            _ = index.updatePage(
                index: pageIndex,
                text: page,
                utf16Start: offset,
                domainTerms: domainTerms
            )
            offset += (page as NSString).length
        }
        index.removePages(from: pages.count)
        return index
    }
}
