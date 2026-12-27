import CoreContextKit
import CoreModelKit
import CoreRecallKit
import CoreTextKit
import Foundation
import Observation
import os

/// 同一书稿与续写锚点对应的只读召回索引缓存，供后台装配与工具轮次复用。
final class RecallIndexCache: @unchecked Sendable {
    private struct Key: Equatable {
        let effectiveUTF16Length: Int
        let contentHash: String
    }

    private struct CacheState: @unchecked Sendable {
        var key: Key?
        var index: ManuscriptRecallIndex?
    }

    private let state = OSAllocatedUnfairLock(initialState: CacheState())

    func index(manuscript: String, continuationAnchor: Int?) -> ManuscriptRecallIndex {
        let prefix = ManuscriptRecallIndex.causalPrefix(
            of: manuscript,
            before: continuationAnchor
        )
        let effectiveLength = (prefix as NSString).length
        let key = Key(
            effectiveUTF16Length: effectiveLength,
            contentHash: ContentHash.of(manuscript)
        )
        if let cached = state.withLock({ cache -> ManuscriptRecallIndex? in
            cache.key == key ? cache.index : nil
        }) {
            return cached
        }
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
    var payload: ProjectPayload

    let manuscriptDoc: ManuscriptDocument
    let conversation: ConversationStore
    let streaming: StreamingRunEngine
    @ObservationIgnored let recallIndexCache = RecallIndexCache()
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    var isReadOnly = false

    let store: FileStore
    enum SaveKind: Equatable {
        case bodyOnly
        case payloadOnly
        case all
    }

    @ObservationIgnored let payloadSaveChannel = DebouncedSaveChannel<SaveKind>(debounceInterval: .seconds(2))
    var isPayloadSaveInFlight: Bool { payloadSaveChannel.isInFlight }
    @ObservationIgnored var savesQuiesced = false
    @ObservationIgnored var nextSaveKind: SaveKind = .all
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

    // MARK: - 落盘

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    func invalidateReFoldBoundary(fromTurnIndex turnIndex: Int) {
        let before = payload.reFoldBoundary
        payload.reFoldBoundary.invalidate(fromTurnIndex: turnIndex)
        if payload.reFoldBoundary != before {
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
        nextSaveKind = .all
        flushSave()
        for _ in 0..<3 {
            await payloadSaveChannel.waitForCompletion()
            if !payloadSaveChannel.isInFlight { break }
        }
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
            guard let self else { return }
            await MainActor.run {
                self.finishFlushSave(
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
