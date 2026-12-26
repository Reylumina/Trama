import CoreModelKit
import CoreNarrativeKit
import CoreTextKit
import Foundation
import Observation

/// 单个书项目的编辑态。
///
/// 负责三项核心职责：持有内存中的项目 Payload、防抖持久化状态变更、提供对话事务级原子操作。
/// 模型调用与提示词组装逻辑由各 Feature 模块实现，本类不包含业务生成逻辑。
@MainActor
@Observable
final class ProjectSession: WindowedManuscriptSession {
    var project: Project
    var payload: ProjectPayload
    /// 独立叙事协调器，负责叙事状态、防抖落盘与增量 BM25 索引。
    @ObservationIgnored var narrative: NarrativeCoordinator!
    /// 有未落盘的改动时为 true，UI 可以显示「保存中」。
    var isDirty = false
    /// 解密/解码失败时只读打开；所有保存入口直接返回，避免覆盖原文件。
    var isReadOnly = false

    /// 正文被「结构性地」改过几次（插入、撤销、导入替换）。
    ///
    /// 用户逐字输入通过 `updateManuscript` 处理，视为内部改动：正文编辑器自身为输入源，
    /// 无需重新回灌文本。插入、撤销及导入正文属于外部变更，编辑器需整体替换文本内容。
    /// 采用版本计数而非字符串全量比对，避免大体量文本在视图重绘时产生不必要的等值比较开销。
    var manuscriptRevision = 0

    /// 正文字数缓存。
    ///
    /// `String.count` 时间复杂度为 O(n)，大文本高频求值会阻塞主线程。
    /// 字数统计随章节扫描在后台异步更新，界面读取缓存值（至多滞后单次防抖周期）。
    var manuscriptCharacterCount: Int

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
    /// 同一时间只允许一次编码/写盘，避免多个编码任务并发抢占 CPU 与内存峰值导致输入或滚动卡顿。
    @ObservationIgnored let payloadSaveChannel = DebouncedSaveChannel<SaveKind>(debounceInterval: .seconds(2))
    var isPayloadSaveInFlight: Bool { payloadSaveChannel.isInFlight }
    /// 外部要整体替换磁盘内容（导入覆盖）期间暂停一切保存。
    ///
    /// 仅在 `quiesceSaves()` 中标记：当内存数据与磁盘新数据并存时，
    /// 避免防抖保存将磁盘上的导入结果误覆盖。
    @ObservationIgnored var savesQuiesced = false
    /// 下一次落盘的范围；打字默认只写正文。
    @ObservationIgnored var nextSaveKind: SaveKind = .all
    /// 章节扫描的防抖任务。
    @ObservationIgnored var chapterScanTask: Task<Void, Never>?
    /// 章节扫描的代号。后发起的扫描结果才允许写回，避免慢任务覆盖新书。
    @ObservationIgnored var chapterScanGeneration = 0
    /// 正文密文是否已解密进内存。打开书时只读 body.meta，编辑/阅读/请求时才置 true。
    @ObservationIgnored var bodyLoaded: Bool
    /// 正文有未落盘的改动。
    var bodyDirty = false
    /// 上一次成功写盘的正文快照，用来只重写变化页。
    var lastSavedManuscript: String?
    /// 保存时落下的块索引；阅读页按块取页，不必拼全文。
    @ObservationIgnored var bodyBlocks: [BodyBlock]?
    @ObservationIgnored var bodyPageCount = 0
    @ObservationIgnored var bodyUTF16Length = 0
    @ObservationIgnored var bodyPageStartOffsets: [Int] = []

    /// 编辑器窗口状态：仅保留正文末尾指定页数，起止均对齐分页边界。
    /// 避免编辑与保存时将全量文本加载至内存。
    @ObservationIgnored var editorWindow: WindowedEditorState?

    init(
        project: Project,
        payload: ProjectPayload,
        store: FileStore,
        readOnly: Bool = false
    ) {
        self.project = project
        self.payload = payload
        self.store = store
        self.isReadOnly = readOnly
        self.bodyLoaded = !payload.manuscript.isEmpty
        self.lastSavedManuscript = bodyLoaded ? payload.manuscript : nil
        self.manuscriptCharacterCount = payload.manuscript.isEmpty
            ? (project.bodyCharacterCount ?? 0)
            : payload.manuscript.count
        // 旧 project.json 没有正文字段时，用 body.meta 补齐（不碰正文密文）。
        // 块索引/页数也在这里读出来，阅读页打开时直接用。
        let meta = store.loadBodyMeta(project.id)
        self.bodyBlocks = meta?.blocks
        self.bodyPageCount = meta?.pageCount ?? 0
        self.bodyUTF16Length = meta?.utf16Length ?? project.bodyUTF16Length ?? 0
        self.bodyPageStartOffsets = meta?.pageStartOffsets ?? []
        if payload.manuscript.isEmpty, let meta {
            self.manuscriptCharacterCount = meta.characterCount
            self.project.bodyCharacterCount = meta.characterCount
            self.project.bodyUTF16Length = meta.utf16Length
        }
        // 若上次进程在生成中途异常退出：将断点状态转换为明确的中断标记。
        _ = self.payload.recoverInterruptedGeneration()
        // 章节信息属于派生索引，缺失时置于后台异步扫描补齐，避免阻塞会话初始化。
        if payload.chapters.isEmpty, !payload.manuscript.isEmpty {
            scanChaptersIfNeeded(payload.manuscript)
        }
        self.narrative = NarrativeCoordinator(
            projectID: project.id,
            fileStore: store,
            isReadOnly: { [weak self] in self?.isReadOnly ?? true },
            isSavesQuiesced: { [weak self] in self?.savesQuiesced ?? true },
            saveGeneration: { [weak self] in self?.payloadSaveChannel.generation ?? -1 }
        )
        self.narrative.onSaveError = { [weak self] message in
            self?.onSaveError?(message)
        }
    }

    // MARK: - 落盘

    /// 落盘失败时通知外层。`AppStore` 在创建会话时接到全局错误条：
    /// 磁盘满/写入失败不能静默把「保存中」熄掉，让用户误以为已保存。
    @ObservationIgnored var onSaveError: ((String) -> Void)?

    func scheduleSave() {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        scheduleSaveTask()
    }

    /// 请求只保存正文/章节；若已有全量保存待执行，不会被降级成只写正文。逐字编辑走这里。
    func scheduleBodySave() {
        guard !isReadOnly, !savesQuiesced else { return }
        scheduleSaveTask()
    }

    /// 生成期检查点：只重写 payload.json 里新收的增量与生成标记。
    ///
    /// 不走 `.all`：正文页没变，`payload.manuscript` 还在内存里；每 3 秒把
    /// 56 万字正文重新编码一遍纯属浪费。正文有未落盘的改动时才升级成全量。
    func scheduleGenerationCheckpoint() {
        guard !isReadOnly, !savesQuiesced else { return }
        if nextSaveKind == .all || bodyDirty || editorWindow != nil {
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
    ///
    /// `saveNow()` 只负责起后台写盘；导出、退后台、切书这些「接下来要读磁盘」
    /// 的路径必须等它落完，否则会读到上一版内容。
    func saveNowAndWait() async {
        guard !isReadOnly, !savesQuiesced else { return }
        nextSaveKind = .all
        flushSave()
        // 写盘期间可能又排了下一轮（编辑仍在继续）：最多再等两轮。
        for _ in 0..<3 {
            await payloadSaveChannel.waitForCompletion()
            if !payloadSaveChannel.isInFlight { break }
        }
        await narrative.saveNowAndWait()
    }

    /// 导入覆盖同名书之前调用：停掉挂起保存，等正在进行的写盘结束。
    ///
    /// 返回后没有挂起保存、也没有进行中的写盘。在 `resumeSaving()` 或
    /// `replaceLoadedState(...)` 之前，任何编辑都只留在内存，不落盘。
    /// 挂起的编辑会先落一次盘：导入失败时用户刚打的字不能丢。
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

    /// 这本书没有被导入覆盖（或写盘失败回滚）时恢复保存。
    func resumeSaving() {
        savesQuiesced = false
    }

    /// 两类范围合并：相同就保持，不同就升级成全量。
    private static func merge(_ lhs: SaveKind?, _ rhs: SaveKind) -> SaveKind {
        guard let lhs, lhs != rhs else { return lhs ?? rhs }
        return .all
    }

    /// 两段正文从哪一页开始不同；只在后台写盘时调用。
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

        // 上一次编码还没结束时不要并排再起一个，只记一个“待保存”。
        // 完成后用最新 payload 再写一次，保证最后一次修改一定落盘。
        guard !payloadSaveChannel.isInFlight else {
            payloadSaveChannel.enqueue(kind, merge: Self.merge)
            return
        }
        let generation = payloadSaveChannel.beginInFlight()

        // 正文没加载过、也没改过，就不要拿空串覆盖正文页。
        // payload-only 检查点不碰正文页，也不去动 bodyDirty 标记。
        let windowSnapshot = kind == .payloadOnly ? nil : editorWindow
        let bodySnapshot: String? = (kind == .payloadOnly || windowSnapshot != nil)
            ? nil
            : ((bodyLoaded || bodyDirty) ? payload.manuscript : nil)
        let hadBodyDirty = bodyDirty
        if kind != .payloadOnly {
            bodyDirty = false
        }

        project.updatedAt = Date()
        project.revision += 1
        let baseProjectSnapshot = project
        // payload 是值类型，拷一份丢后台去编码写盘。整份 JSON 编码 56 万字的正文
        // 在主线程做会掉帧，这活儿不该占 UI 线程。
        let payloadSnapshot = payload
        // 只要正文页已落盘（或在本次写入中即将落盘），写 payload.json 时一律裁掉 manuscript，
        // 避免 `.all` 保存把 500K+ 字正文重复序列化进 payload.json。
        let hasPersistedBodyPages = bodyPageCount > 0 || lastSavedManuscript != nil
        let store = self.store
        let previousManuscript = lastSavedManuscript
        let previousPageStartOffsets = bodyPageStartOffsets
        let previousPageCount = bodyPageCount
        // 先保留 dirty，等编码真正结束再清；期间界面显示“保存中”是对的。
        Task.detached(priority: .utility) { [weak self] in
            let writeResult = Self.performDiskWrite(
                store: store,
                kind: kind,
                baseProject: baseProjectSnapshot,
                payloadSnapshot: payloadSnapshot,
                windowSnapshot: windowSnapshot,
                bodySnapshot: bodySnapshot,
                previousManuscript: previousManuscript,
                previousPageStartOffsets: previousPageStartOffsets,
                previousPageCount: previousPageCount,
                hasPersistedBodyPages: hasPersistedBodyPages
            )
            await MainActor.run { [weak self] in
                self?.finishFlushSave(
                    writeResult: writeResult,
                    bodySnapshot: bodySnapshot,
                    hadBodyDirty: hadBodyDirty,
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
                try store.saveBodyWindow(
                    windowSnapshot.text,
                    startPage: windowSnapshot.startPage,
                    windowStart: windowSnapshot.start,
                    prefixCharacterCount: windowSnapshot.prefixCharacterCount,
                    chapters: chapters,
                    projectID: projectID
                )
            } else if let bodySnapshot {
                try store.saveBody(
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
            outcome.meta = store.loadBodyMeta(projectID)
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
        generation: Int
    ) {
        guard payloadSaveChannel.generation == generation else { return }
        if let chars = writeResult.computedBodyChars, let utf16 = writeResult.computedBodyUTF16 {
            project.bodyCharacterCount = chars
            project.bodyUTF16Length = utf16
        }
        if writeResult.savedBody { lastSavedManuscript = bodySnapshot }
        if let savedMeta = writeResult.savedMeta {
            bodyBlocks = savedMeta.blocks
            bodyPageCount = savedMeta.pageCount
            bodyUTF16Length = savedMeta.utf16Length
            bodyPageStartOffsets = savedMeta.pageStartOffsets
            manuscriptCharacterCount = savedMeta.characterCount
        }
        payloadSaveChannel.endInFlight()
        if let firstError = writeResult.firstError {
            // 保持 dirty，但不再自动重试：磁盘满时每 2 秒重试只会更糟。
            if hadBodyDirty { bodyDirty = true }
            isDirty = true
            payloadSaveChannel.clearQueued()
            onSaveError?("保存失败：\(firstError.localizedDescription)")
            return
        }
        if savesQuiesced {
            // 静默期若有排队改动，保留 isDirty 交由 quiesceSaves 补写，避免丢弃写盘期间的新编辑。
            let hadQueued = payloadSaveChannel.takeQueued() != nil
            isDirty = hadQueued
        } else if let queued = payloadSaveChannel.takeQueued() {
            nextSaveKind = Self.merge(nextSaveKind, queued)
            // 快照之后 payload 又变了：用最新内容再写一次。
            flushSave()
        } else {
            isDirty = false
        }
    }

}

extension ProjectSession: ManagedProjectSession {
    /// 叙事状态有未落盘改动时，后台刷盘与缓存驱逐前需等待其写盘。
    var hasPendingAuxSave: Bool { narrative.hasPendingSave }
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
