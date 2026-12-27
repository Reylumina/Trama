import CoreContextKit
import CoreModelKit
import CoreRecallKit
import CoreTextKit
import Foundation
import Observation
import os

/// 同一书稿与续写锚点对应的只读召回索引缓存，供后台装配与工具轮次复用。
final class RecallIndexCache: Sendable {
    private struct Key: Equatable, Sendable {
        let effectiveUTF16Length: Int
        let revision: Int?
        let contentHash: String?
    }

    private struct CacheState: Sendable {
        var key: Key?
        var index: ManuscriptRecallIndex?
    }

    private let state = OSAllocatedUnfairLock(initialState: CacheState())

    func index(
        manuscript: String,
        continuationAnchor: Int?,
        revision: Int? = nil
    ) -> ManuscriptRecallIndex {
        let fullLength = (manuscript as NSString).length
        let effectiveLength = continuationAnchor.map { max(0, min($0, fullLength)) } ?? fullLength
        let key: Key
        if let revision {
            key = Key(
                effectiveUTF16Length: effectiveLength,
                revision: revision,
                contentHash: nil
            )
        } else {
            key = Key(
                effectiveUTF16Length: effectiveLength,
                revision: nil,
                contentHash: ContentHash.of(manuscript)
            )
        }
        if let cached = state.withLock({ cache -> ManuscriptRecallIndex? in
            cache.key == key ? cache.index : nil
        }) {
            return cached
        }
        let prefix = ManuscriptRecallIndex.causalPrefix(
            of: manuscript,
            before: continuationAnchor
        )
        let built = ManuscriptRecallIndex(causalPrefix: prefix)
        return state.withLock { cache in
            if cache.key == key, let existing = cache.index {
                return existing
            }
            cache.key = key
            cache.index = built
            return built
        }
    }

    func invalidate() {
        state.withLock { cache in
            cache.key = nil
            cache.index = nil
        }
    }
}

/// 单个书项目的编辑态，组合持有 `manuscriptDoc`、`conversation` 与 `streaming`。
@MainActor
@Observable
final class ProjectSession {
    var project: Project
    /// 当前选中的正文锚点：续写从这里之后开始。nil 表示从正文末尾续写。
    var continuationAnchor: Int?
    /// 「插入正文」的凭据栈，用于撤销。
    var bodyAppendReceipts: [BodyAppendReceipt]
    /// 续写时发送整篇正文还是仅发送末尾片段。
    var bodyPromptSendWhole: Bool
    /// 仅发送末尾正文时截取的码点上限。
    var bodyPromptTailCodePoints: Int
    /// 历史对话 ReFold 可逆折叠边界。
    var reFoldBoundary: ReFoldBoundary

    let manuscriptDoc: ManuscriptDocument
    let conversation: ConversationStore
    let streaming: StreamingRunEngine
    @ObservationIgnored let recallIndexCache = RecallIndexCache()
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

    @ObservationIgnored let payloadSaveChannel = DebouncedSaveChannel<SaveKind>(debounceInterval: .seconds(2))
    var isPayloadSaveInFlight: Bool { payloadSaveChannel.isInFlight }
    @ObservationIgnored var savesQuiesced = false
    @ObservationIgnored var nextSaveKind: SaveKind = .all
    @ObservationIgnored private var lastFlushFailed = false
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
        preloadedSnapshots: [RequestSnapshot]? = nil
    ) {
        var initialProject = project
        var initialPayload = payload
        _ = initialPayload.recoverInterruptedGeneration()

        let meta = hasPreloadedBodyMeta ? preloadedBodyMeta : store.loadBodyMeta(project.id)
        if initialPayload.manuscript.isEmpty, let meta {
            initialProject.bodyCharacterCount = meta.characterCount
            initialProject.bodyUTF16Length = meta.utf16Length
        }

        self.project = initialProject
        self.continuationAnchor = initialPayload.continuationAnchor
        self.bodyAppendReceipts = initialPayload.bodyAppendReceipts
        self.bodyPromptSendWhole = initialPayload.bodyPromptSendWhole
        self.bodyPromptTailCodePoints = initialPayload.bodyPromptTailCodePoints
        self.reFoldBoundary = initialPayload.reFoldBoundary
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

        wireComposedCollaborators()

        if manuscriptDoc.chapters.isEmpty, !initialPayload.manuscript.isEmpty {
            manuscriptDoc.scanChaptersIfNeeded(initialPayload.manuscript)
        }
    }

    private func wireComposedCollaborators() {
        manuscriptDoc.onRequestBodySave = { [weak self] in self?.scheduleBodySave() }
        manuscriptDoc.onDidMutateContent = { [weak self] in self?.recallIndexCache.invalidate() }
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
            self?.invalidateReFoldBoundary(fromTurnIndex: turnIndex)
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
            bodyPromptSendWhole: bodyPromptSendWhole,
            bodyPromptTailCodePoints: bodyPromptTailCodePoints,
            reFoldBoundary: reFoldBoundary,
            composerDraft: conversation.composerDraft,
            bodyAppendReceipts: bodyAppendReceipts,
            generatingMessageID: conversation.generatingMessageID,
            interruptedMessageIDs: conversation.interruptedMessageIDs.isEmpty ? nil : conversation.interruptedMessageIDs
        )
    }

    // MARK: - 落盘

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        let before = reFoldBoundary
        reFoldBoundary.invalidate(fromTurnIndex: turnIndex)
        if reFoldBoundary != before {
            scheduleSave()
        }
    }

    func scheduleBodySave() {
        guard !isReadOnly, !savesQuiesced else { return }
        scheduleSaveTask()
    }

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
    }

    /// 取消未执行的保存并推进写入令牌，阻止在途写盘覆盖回收站或删除操作。
    func invalidatePendingSaves() {
        savesQuiesced = true
        payloadSaveChannel.invalidateAndReset()
        manuscriptDoc.isSaveInFlight = false
        isDirty = false
        ProjectPersistenceRuntime.advanceWriteToken(for: project.id)
    }

    /// 取消与当前会话关联的流式生成。
    func cancelBackgroundWork() {
        streaming.stop()
    }

    func quiesceSaves() async {
        payloadSaveChannel.cancelDebounce()
        payloadSaveChannel.clearQueued()
        savesQuiesced = true
        while payloadSaveChannel.isInFlight {
            await payloadSaveChannel.waitForCompletion()
        }
        if !isReadOnly, isDirty {
            nextSaveKind = .all
            flushSave(bypassQuiesce: true)
        }
        while payloadSaveChannel.isInFlight {
            await payloadSaveChannel.waitForCompletion()
        }
        payloadSaveChannel.clearQueued()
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
}

extension ProjectSession: ManagedProjectSession {
    var hasPendingAuxSave: Bool { conversation.snapshotsDirty }
    var isStreaming: Bool { streaming.isGenerating }
    func flushPendingStreamDelta() { streaming.checkpoint() }
}
