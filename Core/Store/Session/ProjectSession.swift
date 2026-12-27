import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Observation

/// 单个书项目的编辑态。
///
/// 通过组合持有 `manuscriptDoc`（分页与窗口正文）、`conversation`（对话/草稿/请求快照）、
/// `streaming`（流式执行引擎与后台租约）与 `narrative`（叙事状态与持久化）。
@MainActor
@Observable
final class ProjectSession {
    var project: Project
    var payload: ProjectPayload

    let manuscriptDoc: ManuscriptDocument
    let conversation: ConversationStore
    let streaming: StreamingRunEngine
    /// 独立叙事协调器，负责叙事状态、防抖落盘与增量 BM25 索引。
    @ObservationIgnored var narrative: NarrativeCoordinator!
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    var isReadOnly = false

    let store: FileStore
    enum SaveKind: Equatable {
        /// 只写正文页和 body.meta，payload.json 不动。
        case bodyOnly
        /// 只写 payload.json（生成期检查点）：不写正文页，已落盘的正文不再序列化。
        case payloadOnly
        /// 正文页、body.meta 与 payload.json 都写。
        case all
    }

    /// 防抖窗口：正文边打边存，2 秒足够合并连续输入。
    @ObservationIgnored let payloadSaveChannel = DebouncedSaveChannel<SaveKind>(debounceInterval: .seconds(2))
    var isPayloadSaveInFlight: Bool { payloadSaveChannel.isInFlight }
    /// 外部要整体替换磁盘内容（导入覆盖）期间暂停一切保存。
    @ObservationIgnored var savesQuiesced = false
    /// 下一次落盘的范围；打字默认只写正文。
    @ObservationIgnored var nextSaveKind: SaveKind = .all

    /// 落盘失败时通知外层。
    @ObservationIgnored var onSaveError: ((String) -> Void)?

    // MARK: - 便捷只读/转发入口（单一真相源在组合对象内）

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
    var canReadByPage: Bool { manuscriptDoc.canReadByPage }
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
        self.payload = initialPayload
        self.store = store
        self.isReadOnly = readOnly

        self.manuscriptDoc = ManuscriptDocument(
            projectID: project.id,
            store: store,
            initialManuscript: initialPayload.manuscript,
            projectBodyCharacterCount: initialProject.bodyCharacterCount,
            projectBodyUTF16Length: initialProject.bodyUTF16Length,
            meta: meta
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

        if initialPayload.chapters.isEmpty, !initialPayload.manuscript.isEmpty {
            manuscriptDoc.scanChaptersIfNeeded(initialPayload.manuscript)
        }
    }

    private func wireComposedCollaborators() {
        manuscriptDoc.readProjectTitle = { [weak self] in self?.project.title ?? "" }
        manuscriptDoc.isReadOnly = { [weak self] in self?.isReadOnly ?? true }
        manuscriptDoc.isPayloadSaveInFlight = { [weak self] in self?.isPayloadSaveInFlight ?? false }
        manuscriptDoc.readManuscriptBuffer = { [weak self] in self?.payload.manuscript ?? "" }
        manuscriptDoc.writeManuscriptBuffer = { [weak self] text in self?.payload.manuscript = text }
        manuscriptDoc.readChapters = { [weak self] in self?.payload.chapters ?? [] }
        manuscriptDoc.writeChapters = { [weak self] chapters in self?.payload.chapters = chapters }
        manuscriptDoc.onScheduleBodySave = { [weak self] in self?.scheduleBodySave() }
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

    // MARK: - 重置本书状态

    /// 重置本书状态：保留正文与章节，清空档案、剧情、语料、对话记录与定位锚点。
    func resetBookState(now: Date = Date()) {
        guard !isReadOnly else { return }
        narrative.resetForBookClear(now: now)
        conversation.resetForBookClear()
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        payload.bodyAppendReceipts = []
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
        nextSaveKind = .all
        flushSave()
        for _ in 0..<3 {
            await payloadSaveChannel.waitForCompletion()
            if !payloadSaveChannel.isInFlight { break }
        }
        await narrative.saveNowAndWait()
    }

    /// 导入覆盖同名书之前调用：停掉挂起保存，等正在进行的写盘结束。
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
        guard let lhs, lhs != rhs else { return lhs ?? rhs }
        return .all
    }

    private nonisolated static func changedPageIndex(
        previous: String?,
        current: String,
        pageStartOffsets: [Int],
        pageCount: Int
    ) -> Int {
        guard let previous else { return 0 }
        let old = previous as NSString
        let new = current as NSString
        let shared = min(old.length, new.length)
        var index = 0
        while index < shared, old.character(at: index) == new.character(at: index) {
            index += 1
        }
        if index < shared {
            index = UTF16Boundary.alignBackward(index, in: new)
        }
        return pageIndex(
            forUTF16Offset: index,
            pageStartOffsets: pageStartOffsets,
            pageCount: pageCount
        )
    }

    private nonisolated static func pageIndex(
        forUTF16Offset offset: Int,
        pageStartOffsets: [Int],
        pageCount: Int
    ) -> Int {
        guard pageCount > 0, pageStartOffsets.count == pageCount else {
            return max(0, offset / max(1, FileStore.bodyPageSize))
        }
        return FileStore.BodyMeta.pageIndex(
            forUTF16Offset: offset,
            pageStartOffsets: pageStartOffsets,
            pageCount: pageCount,
            pageSize: FileStore.bodyPageSize
        )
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

        let bodySave = manuscriptDoc.beginSaveSnapshot(payloadOnly: kind == .payloadOnly)
        let hadSnapshotsDirty = conversation.snapshotsDirty
        let snapshotsToSave: [RequestSnapshot]? = hadSnapshotsDirty ? conversation.requestSnapshots : nil
        if hadSnapshotsDirty {
            conversation.snapshotsDirty = false
        }

        project.updatedAt = Date()
        project.revision += 1
        let baseProjectSnapshot = project
        var payloadSnapshot = payload
        conversation.apply(to: &payloadSnapshot)
        let store = self.store
        Task.detached(priority: .utility) { [weak self] in
            let writeResult = Self.performDiskWrite(
                store: store,
                kind: kind,
                baseProject: baseProjectSnapshot,
                payloadSnapshot: payloadSnapshot,
                snapshotsToSave: snapshotsToSave,
                windowSnapshot: bodySave.window,
                bodySnapshot: bodySave.body,
                previousManuscript: bodySave.previousManuscript,
                previousPageStartOffsets: bodySave.previousPageStartOffsets,
                previousPageCount: bodySave.previousPageCount,
                hasPersistedBodyPages: bodySave.hasPersistedBodyPages
            )
            await MainActor.run { [weak self] in
                self?.finishFlushSave(
                    writeResult: writeResult,
                    bodySnapshot: bodySave.body,
                    hadBodyDirty: bodySave.hadBodyDirty,
                    hadSnapshotsDirty: hadSnapshotsDirty,
                    generation: generation
                )
            }
        }
    }

    private struct FlushWriteResult {
        var computedBodyChars: Int?
        var computedBodyUTF16: Int?
        var savedBody: Bool
        var savedMeta: FileStore.BodyMeta?
        var firstError: Error?

        mutating func record(_ error: Error) {
            if firstError == nil { firstError = error }
        }
    }

    private struct BodyWriteOutcome {
        var saved = false
        var meta: FileStore.BodyMeta?
        var error: Error?
    }

    private nonisolated static func performDiskWrite(
        store: FileStore,
        kind: SaveKind,
        baseProject: Project,
        payloadSnapshot: ProjectPayload,
        snapshotsToSave: [RequestSnapshot]?,
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        previousManuscript: String?,
        previousPageStartOffsets: [Int],
        previousPageCount: Int,
        hasPersistedBodyPages: Bool
    ) -> FlushWriteResult {
        var projectSnapshot = baseProject
        var result = FlushWriteResult(savedBody: false)
        if kind != .payloadOnly {
            applyBodyCounts(
                windowSnapshot: windowSnapshot,
                bodySnapshot: bodySnapshot,
                project: &projectSnapshot,
                result: &result
            )
        }
        do {
            try store.saveProject(projectSnapshot)
        } catch {
            result.record(error)
        }
        if let snapshotsToSave {
            do {
                try store.saveRequestSnapshots(snapshotsToSave, projectID: projectSnapshot.id)
            } catch {
                result.record(error)
            }
        }
        let bodyWrite = writeBody(
            store: store,
            projectID: projectSnapshot.id,
            chapters: payloadSnapshot.chapters,
            windowSnapshot: windowSnapshot,
            bodySnapshot: bodySnapshot,
            previousManuscript: previousManuscript,
            previousPageStartOffsets: previousPageStartOffsets,
            previousPageCount: previousPageCount
        )
        result.savedBody = bodyWrite.saved
        result.savedMeta = bodyWrite.meta
        if let error = bodyWrite.error {
            result.record(error)
        }
        if kind == .all || kind == .payloadOnly {
            writePayload(
                store: store,
                payloadSnapshot: payloadSnapshot,
                projectID: projectSnapshot.id,
                hasPersistedBodyPages: hasPersistedBodyPages,
                savedBody: result.savedBody,
                result: &result
            )
        }
        return result
    }

    private nonisolated static func applyBodyCounts(
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        project: inout Project,
        result: inout FlushWriteResult
    ) {
        let counts: (chars: Int, utf16: Int)
        if let windowSnapshot {
            counts = (
                windowSnapshot.prefixCharacterCount + windowSnapshot.text.count,
                windowSnapshot.totalLength
            )
        } else if let bodySnapshot {
            counts = (bodySnapshot.count, (bodySnapshot as NSString).length)
        } else {
            return
        }
        result.computedBodyChars = counts.chars
        result.computedBodyUTF16 = counts.utf16
        project.bodyCharacterCount = counts.chars
        project.bodyUTF16Length = counts.utf16
    }

    private nonisolated static func writeBody(
        store: FileStore,
        projectID: String,
        chapters: [Chapter],
        windowSnapshot: WindowedEditorState?,
        bodySnapshot: String?,
        previousManuscript: String?,
        previousPageStartOffsets: [Int],
        previousPageCount: Int
    ) -> BodyWriteOutcome {
        var outcome = BodyWriteOutcome()
        do {
            if let windowSnapshot {
                outcome.meta = try store.saveBodyWindow(
                    windowSnapshot.text,
                    startPage: windowSnapshot.startPage,
                    windowStart: windowSnapshot.start,
                    prefixCharacterCount: windowSnapshot.prefixCharacterCount,
                    chapters: chapters,
                    projectID: projectID
                )
            } else if let bodySnapshot {
                outcome.meta = try store.saveBody(
                    bodySnapshot,
                    chapters: chapters,
                    projectID: projectID,
                    changedFromPage: changedPageIndex(
                        previous: previousManuscript,
                        current: bodySnapshot,
                        pageStartOffsets: previousPageStartOffsets,
                        pageCount: previousPageCount
                    )
                )
            } else {
                return outcome
            }
            outcome.saved = true
        } catch {
            outcome.error = error
        }
        return outcome
    }

    private nonisolated static func writePayload(
        store: FileStore,
        payloadSnapshot: ProjectPayload,
        projectID: String,
        hasPersistedBodyPages: Bool,
        savedBody: Bool,
        result: inout FlushWriteResult
    ) {
        var payloadForDisk = payloadSnapshot
        if (savedBody || hasPersistedBodyPages), !payloadForDisk.manuscript.isEmpty {
            payloadForDisk.manuscript = ""
        }
        do {
            try store.savePayload(payloadForDisk, projectID: projectID)
        } catch {
            result.record(error)
        }
    }

    private func finishFlushSave(
        writeResult: FlushWriteResult,
        bodySnapshot: String?,
        hadBodyDirty: Bool,
        hadSnapshotsDirty: Bool,
        generation: Int
    ) {
        guard payloadSaveChannel.generation == generation else { return }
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
        payloadSaveChannel.endInFlight()
        if let firstError = writeResult.firstError {
            if hadSnapshotsDirty { conversation.snapshotsDirty = true }
            isDirty = true
            payloadSaveChannel.clearQueued()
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
            isDirty = false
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
