import CoreModelKit
import CoreTextKit
import Foundation
import Observation

/// 窗口编辑状态：仅保留正文末尾指定页数，起止均对齐分页边界。
struct WindowedEditorState {
    var startPage: Int
    var start: Int
    var text: String
    var prefixCharacterCount: Int
    var totalLength: Int
}

/// 单书正文分页、尾部窗口编辑、章节索引与尾追加的组合文档对象。
///
/// 直接持有正文缓冲与章节列表，仅通过最小事件钩子向上通知编辑、偏移平移、只读切换与落盘请求。
@MainActor
@Observable
final class ManuscriptDocument {
    let projectID: String
    let store: FileStore

    /// 供只读提示文案使用的书名快照。
    @ObservationIgnored var projectTitle: String
    /// 只读保护标记；置为 true 后禁止修改与保存。
    @ObservationIgnored var isReadOnly: Bool
    /// 宿主会话是否正在执行写盘；用于判断分页只读路径是否安全。
    @ObservationIgnored var isSaveInFlight: Bool = false

    /// 章节索引（单一真相源，供目录、阅读页与落盘共同读取）。
    var chapters: [Chapter]

    /// 正文被结构性修改的次数（插入、撤销、导入替换、窗口扩容）。
    ///
    /// 逐字输入不递增该值，避免 `UITextView` 重载全文导致光标丢失。
    var manuscriptRevision = 0

    /// 正文字数缓存（随章节扫描与写入元数据异步更新，避免热路径 O(n) `String.count`）。
    var manuscriptCharacterCount: Int

    /// 正文有未落盘的改动。
    var bodyDirty = false

    /// 内存正文缓冲；未加载分页时为空串。
    @ObservationIgnored private(set) var storedManuscript: String
    /// 正文密文是否已解密进内存。打开书时只读 `body.meta`，按需加载时才置 true。
    @ObservationIgnored private(set) var bodyLoaded: Bool
    /// 上一次成功写盘的正文快照，用于增量重写变化页。
    @ObservationIgnored private(set) var lastSavedManuscript: String?
    /// 分页块索引与偏移表。
    @ObservationIgnored private(set) var bodyBlocks: [BodyBlock]?
    @ObservationIgnored private(set) var bodyPageCount = 0
    @ObservationIgnored private(set) var bodyUTF16Length = 0
    @ObservationIgnored private(set) var bodyPageStartOffsets: [Int] = []
    /// 编辑器尾部窗口状态。
    @ObservationIgnored private(set) var editorWindow: WindowedEditorState?
    /// 章节扫描防抖任务与代号。
    @ObservationIgnored private var chapterScanTask: Task<Void, Never>?
    @ObservationIgnored private var chapterScanGeneration = 0

    /// 由宿主 `ProjectSession` 注入的最小单向上报钩子（零数据存储回调）。
    @ObservationIgnored var onRequestBodySave: () -> Void = {}
    @ObservationIgnored var onAdjustOffsets: (String, String, Int, NSRange?, Int) -> Void = { _, _, _, _, _ in }
    @ObservationIgnored var onDidMutateContent: () -> Void = {}
    @ObservationIgnored var onReadOnlyTriggered: (String) -> Void = { _ in }

    init(
        projectID: String,
        projectTitle: String = "",
        store: FileStore,
        initialManuscript: String,
        initialChapters: [Chapter] = [],
        projectBodyCharacterCount: Int?,
        projectBodyUTF16Length: Int?,
        meta: FileStore.BodyMeta?,
        isReadOnly: Bool = false
    ) {
        self.projectID = projectID
        self.projectTitle = projectTitle
        self.store = store
        self.isReadOnly = isReadOnly
        self.storedManuscript = initialManuscript
        self.chapters = initialChapters.isEmpty ? (meta?.chapters ?? []) : initialChapters
        self.bodyLoaded = !initialManuscript.isEmpty
        self.lastSavedManuscript = bodyLoaded ? initialManuscript : nil
        self.manuscriptCharacterCount = initialManuscript.isEmpty
            ? (projectBodyCharacterCount ?? 0)
            : initialManuscript.count
        self.bodyBlocks = meta?.blocks
        self.bodyPageCount = meta?.pageCount ?? 0
        self.bodyUTF16Length = meta?.utf16Length ?? projectBodyUTF16Length ?? 0
        self.bodyPageStartOffsets = meta?.pageStartOffsets ?? []
        if initialManuscript.isEmpty, let meta {
            self.manuscriptCharacterCount = meta.characterCount
        }
    }

    // MARK: - 导出快照（不触发窗口坍缩）

    enum ExportSourceSnapshot: Sendable {
        case loaded(String)
        case window(startPage: Int, tailText: String)
        case pagedOnDisk
    }

    func exportSourceSnapshot() -> ExportSourceSnapshot {
        if bodyLoaded {
            return .loaded(storedManuscript)
        }
        if let editorWindow {
            return .window(startPage: editorWindow.startPage, tailText: editorWindow.text)
        }
        if bodyPageCount > 0 {
            return .pagedOnDisk
        }
        return .loaded(storedManuscript)
    }

    // MARK: - 窗口与分页状态查询

    var isWindowEditing: Bool { editorWindow != nil }

    /// 窗口在全文中的 UTF-16 起点；非窗口模式下为 0。
    var editorWindowStart: Int { editorWindow?.start ?? 0 }

    /// 全屏编辑器使用的正文。窗口存在时只返回尾部窗口。
    var editorText: String {
        if let editorWindow { return editorWindow.text }
        return manuscript
    }

    /// 窗口模式下全文 UTF-16 长度。
    var editorLength: Int {
        if let editorWindow { return editorWindow.totalLength }
        return manuscriptLength
    }

    /// 阅读页分页来源是否可用。一旦正在窗口编辑、待落盘或刚进入全文态就回退全文。
    var canReadByPage: Bool {
        !bodyLoaded
            && editorWindow == nil
            && !bodyDirty
            && !isSaveInFlight
            && bodyPageCount > 0
            && !(bodyBlocks?.isEmpty ?? true)
    }

    /// 正文文本。首次访问会同步解密；视图层应优先在 task/action 里调用。
    var manuscript: String {
        loadManuscriptIfNeeded()
        return storedManuscript
    }

    /// 当前已加载的正文（不触发解密或窗口坍缩），供序列化与轻量读取使用。
    var loadedManuscript: String {
        bodyLoaded ? storedManuscript : ""
    }

    /// 正文 UTF-16 长度。正文未加载时读项目元数据，不碰密文。
    var manuscriptLength: Int {
        if let editorWindow { return editorWindow.totalLength }
        if bodyLoaded { return (storedManuscript as NSString).length }
        return bodyUTF16Length
    }

    /// 正文 UTF-16 长度（不触发全本解密，也不折叠编辑窗口）。
    var manuscriptUTF16Length: Int { manuscriptLength }

    func hasPersistedBodyPages() -> Bool {
        bodyPageCount > 0 || lastSavedManuscript != nil
    }

    func editorLocalCursor(_ global: Int) -> Int {
        guard let editorWindow else { return global }
        return min(max(global - editorWindow.start, 0), (editorWindow.text as NSString).length)
    }

    func editorGlobalCursor(_ local: Int) -> Int {
        guard let editorWindow else { return local }
        return editorWindow.start + local
    }

    func pageIndex(forUTF16Offset offset: Int) -> Int {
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

    func pageStartOffset(for pageIndex: Int) -> Int {
        if bodyPageStartOffsets.indices.contains(pageIndex) {
            return bodyPageStartOffsets[pageIndex]
        }
        return max(0, pageIndex) * FileStore.bodyPageSize
    }

    /// 阅读页单页解密。只在主线程、按需调用。
    func bodyPage(_ index: Int) -> String? {
        store.loadBodyPage(projectID, index: index)
    }

    // MARK: - 落盘快照与回写

    struct SaveSnapshot {
        let window: WindowedEditorState?
        let body: String?
        let previousManuscript: String?
        let previousPageStartOffsets: [Int]
        let previousPageCount: Int
        let hadBodyDirty: Bool
        let hasPersistedBodyPages: Bool
    }

    func beginSaveSnapshot(payloadOnly: Bool) -> SaveSnapshot {
        let windowSnapshot = payloadOnly ? nil : editorWindow
        let bodySnapshot: String? = (payloadOnly || windowSnapshot != nil)
            ? nil
            : ((bodyLoaded || bodyDirty) ? storedManuscript : nil)
        let hadBodyDirty = bodyDirty
        if !payloadOnly {
            bodyDirty = false
        }
        return SaveSnapshot(
            window: windowSnapshot,
            body: bodySnapshot,
            previousManuscript: lastSavedManuscript,
            previousPageStartOffsets: bodyPageStartOffsets,
            previousPageCount: bodyPageCount,
            hadBodyDirty: hadBodyDirty,
            hasPersistedBodyPages: hasPersistedBodyPages()
        )
    }

    func applySaveResult(
        savedBody: Bool,
        bodySnapshot: String?,
        savedMeta: FileStore.BodyMeta?,
        failed: Bool,
        hadBodyDirty: Bool
    ) {
        if savedBody { lastSavedManuscript = bodySnapshot }
        if let savedMeta {
            bodyBlocks = savedMeta.blocks
            bodyPageCount = savedMeta.pageCount
            bodyUTF16Length = savedMeta.utf16Length
            bodyPageStartOffsets = savedMeta.pageStartOffsets
            manuscriptCharacterCount = savedMeta.characterCount
        }
        if failed, hadBodyDirty {
            bodyDirty = true
        }
    }

    func resetAfterImport(
        manuscript: String,
        chapters: [Chapter],
        meta: FileStore.BodyMeta?,
        isReadOnly: Bool = false
    ) {
        chapterScanTask?.cancel()
        chapterScanTask = nil
        chapterScanGeneration &+= 1
        self.isReadOnly = isReadOnly
        self.storedManuscript = manuscript
        self.chapters = chapters.isEmpty ? (meta?.chapters ?? []) : chapters
        bodyLoaded = false
        bodyDirty = false
        lastSavedManuscript = nil
        editorWindow = nil
        if let meta {
            bodyBlocks = meta.blocks
            bodyPageCount = meta.pageCount
            bodyUTF16Length = meta.utf16Length
            bodyPageStartOffsets = meta.pageStartOffsets
            manuscriptCharacterCount = meta.characterCount
        } else {
            bodyBlocks = nil
            bodyPageCount = 0
            bodyPageStartOffsets = []
            bodyUTF16Length = (manuscript as NSString).length
            manuscriptCharacterCount = manuscript.count
        }
        manuscriptRevision += 1
    }

    // MARK: - 尾部窗口编辑

    /// 进入全屏编辑前只解密尾部两页；缺少分页元数据时回退全文。
    func beginWindowedEditing() {
        guard editorWindow == nil, !bodyLoaded else { return }
        guard let meta = store.loadBodyMeta(projectID),
              meta.pageCount > 0,
              !meta.blocks.isEmpty
        else {
            loadManuscriptIfNeeded()
            return
        }
        let pageCount = meta.pageCount
        let startPage = max(0, pageCount - 2)
        let start = meta.pageStart(forPageIndex: startPage)
        guard let text = loadBodyPageRange(startPage..<pageCount) else {
            loadManuscriptIfNeeded()
            return
        }
        let length = (text as NSString).length
        guard !text.isEmpty, start + length == meta.utf16Length else {
            loadManuscriptIfNeeded()
            return
        }
        editorWindow = WindowedEditorState(
            startPage: startPage,
            start: start,
            text: text,
            prefixCharacterCount: max(0, meta.characterCount - text.count),
            totalLength: meta.utf16Length
        )
        manuscriptCharacterCount = meta.characterCount
    }

    func updateEditorText(
        _ text: String,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        guard !isReadOnly else { return }
        guard var window = editorWindow else {
            updateManuscript(
                text,
                editedRange: editedRange,
                replacementUTF16Length: replacementUTF16Length
            )
            return
        }
        let previousText = window.text
        window.text = text
        window.totalLength = window.start + (text as NSString).length
        editorWindow = window
        onAdjustOffsets(previousText, text, window.start, editedRange, replacementUTF16Length)
        onDidMutateContent()
        bodyDirty = true
        manuscriptCharacterCount = window.prefixCharacterCount + text.count
        onRequestBodySave()
    }

    func updateManuscript(
        _ text: String,
        editedRange: NSRange? = nil,
        replacementUTF16Length: Int = 0
    ) {
        guard !isReadOnly else { return }
        let previousText = storedManuscript
        storedManuscript = text
        onDidMutateContent()
        onAdjustOffsets(previousText, text, 0, editedRange, replacementUTF16Length)
        bodyLoaded = true
        bodyDirty = true
        onRequestBodySave()
        scheduleChapterScan()
    }

    /// 章节跳到窗口之前时，把窗口起点扩到目标页；终点仍是书末。
    func reloadEditorWindow(containing offset: Int) {
        guard let current = editorWindow,
              let meta = store.loadBodyMeta(projectID),
              meta.pageCount > 0
        else {
            beginWindowedEditing()
            return
        }
        let pageCount = meta.pageCount
        let targetPage = min(meta.pageIndex(forUTF16Offset: offset), pageCount - 1)
        guard targetPage < current.startPage else { return }
        guard let earlierText = loadBodyPageRange(targetPage..<current.startPage) else { return }
        let combined = earlierText + current.text
        let earlierUTF16 = (earlierText as NSString).length
        let newStart = max(0, current.start - earlierUTF16)
        let newTotalLength = newStart + (combined as NSString).length
        editorWindow = WindowedEditorState(
            startPage: targetPage,
            start: newStart,
            text: combined,
            prefixCharacterCount: max(0, current.prefixCharacterCount - earlierText.count),
            totalLength: newTotalLength
        )
        manuscriptRevision += 1
    }

    /// 编辑器退出时仅扫描当前窗口内的章节；仅在正文已修改或章节变更时请求落盘。
    func finishWindowEditing() {
        guard let window = editorWindow else { return }
        let snapshot = window.text
        let windowStart = window.start
        let wasDirty = bodyDirty
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) {
                ChapterScanner.scan(snapshot)
            }.value
            guard let self,
                  self.chapterScanGeneration == token,
                  self.editorWindow?.text == snapshot
            else { return }
            let prefix = self.chapters.filter { $0.location < windowStart }
            let shifted = scanned.map {
                Chapter(title: $0.title, location: $0.location + windowStart)
            }
            let updatedChapters = prefix + shifted
            let chaptersChanged = updatedChapters != self.chapters
            if chaptersChanged {
                self.chapters = updatedChapters
            }
            if !self.isReadOnly && (wasDirty || self.bodyDirty || chaptersChanged) {
                self.onRequestBodySave()
            }
        }
    }

    /// 尾页追加：已处于尾部窗口时原地追加，不坍缩编辑器窗口。
    func appendTextPreservingWindow(_ rawText: String) -> BodyAppendReceipt? {
        guard !isReadOnly else { return nil }
        guard var window = editorWindow else { return nil }
        let paragraph = rawText.trimmingCharacters(in: .newlines)
        let separator = Self.paragraphSeparator(for: window.text, paragraph: paragraph)
        let appended = separator + paragraph
        let previousText = window.text
        let insertLocation = window.totalLength
        window.text += appended
        window.totalLength = window.start + (window.text as NSString).length
        editorWindow = window
        onAdjustOffsets(
            previousText,
            window.text,
            window.start,
            NSRange(location: (previousText as NSString).length, length: 0),
            (appended as NSString).length
        )
        onDidMutateContent()
        bodyDirty = true
        manuscriptCharacterCount = window.prefixCharacterCount + window.text.count
        manuscriptRevision += 1
        finishWindowEditing()
        onRequestBodySave()
        return BodyAppendReceipt(location: insertLocation, text: appended)
    }

    /// 撤销末尾追加：若凭据落在当前尾部窗口内，原地移除而不坍缩窗口。
    func undoReceiptPreservingWindow(_ receipt: BodyAppendReceipt) -> Bool? {
        guard let window = editorWindow else { return nil }
        guard receipt.location >= window.start else { return false }
        let localStart = receipt.location - window.start
        let ns = window.text as NSString
        let length = (receipt.text as NSString).length
        guard localStart >= 0, localStart <= ns.length else { return false }
        let safeLength = max(0, min(length, ns.length - localStart))
        let current = ns.substring(with: NSRange(location: localStart, length: safeLength))
        guard current == receipt.text else { return false }
        let updated = ns.replacingCharacters(
            in: NSRange(location: localStart, length: safeLength),
            with: ""
        )
        var nextWindow = window
        nextWindow.text = updated
        nextWindow.totalLength = nextWindow.start + (updated as NSString).length
        editorWindow = nextWindow
        onAdjustOffsets(
            window.text,
            updated,
            nextWindow.start,
            NSRange(location: localStart, length: safeLength),
            0
        )
        onDidMutateContent()
        bodyDirty = true
        manuscriptCharacterCount = nextWindow.prefixCharacterCount + updated.count
        manuscriptRevision += 1
        finishWindowEditing()
        onRequestBodySave()
        return true
    }

    static func paragraphSeparator(for body: String, paragraph: String) -> String {
        if body.isEmpty || paragraph.isEmpty {
            return ""
        } else if body.hasSuffix("\n\n") {
            return ""
        } else if body.hasSuffix("\n") {
            return "\n"
        } else {
            return "\n\n"
        }
    }

    /// 仅在外部需要完整正文时，才补读前置分页并拼接全文；不强制标脏或触发重加密落盘。
    func collapseEditorWindow() {
        guard let window = editorWindow else { return }
        let prefix: String
        if window.startPage > 0 {
            guard let loadedPrefix = loadBodyPageRange(0..<window.startPage) else {
                isReadOnly = true
                onReadOnlyTriggered("正文前序分页读取失败，已切换只读以防止数据覆盖")
                return
            }
            prefix = loadedPrefix
        } else {
            prefix = ""
        }
        let full = prefix + window.text
        storedManuscript = full
        bodyLoaded = true
        editorWindow = nil
        manuscriptCharacterCount = full.count
        manuscriptRevision += 1
    }

    func prepareForFullReplacement(with text: String) {
        guard !isReadOnly else { return }
        storedManuscript = text
        onDidMutateContent()
        editorWindow = nil
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        rescanChapters()
    }

    /// 按需解密正文；打开书时不调用，仅在编辑、阅读或拼装提示词前调用。
    func loadManuscriptIfNeeded() {
        if editorWindow != nil {
            collapseEditorWindow()
            return
        }
        guard !bodyLoaded else { return }
        let text: String
        switch store.loadBodyResult(projectID) {
        case .loaded(let doc):
            text = doc.text
        case .missing:
            text = storedManuscript
        case .corrupted:
            isReadOnly = true
            onReadOnlyTriggered("「\(projectTitle)」的正文无法解密或页文件缺失，已按只读打开，当前修改不会写回磁盘。")
            return
        case .keyUnavailable:
            isReadOnly = true
            onReadOnlyTriggered("系统钥匙串暂时不可用，「\(projectTitle)」的正文已按只读打开，请解锁设备后重试。")
            return
        }
        storedManuscript = text
        bodyLoaded = true
        manuscriptCharacterCount = text.count
        if chapters.isEmpty, !text.isEmpty {
            scanChaptersIfNeeded(text, updatesCharacterCount: false)
        }
    }

    func replaceStoredManuscript(_ text: String) {
        storedManuscript = text
        onDidMutateContent()
    }

    func markFullLoadedAndDirty(rescan: Bool) {
        bodyLoaded = true
        bodyDirty = true
        manuscriptRevision += 1
        if rescan { rescanChapters() }
    }

    func noteManuscriptEdited() {
        manuscriptRevision += 1
    }

    func refreshDerivedValues() {
        let current = storedManuscript
        guard bodyLoaded || !current.isEmpty else { return }
        guard chapters.isEmpty else { return }
        scanChaptersIfNeeded(current, updatesCharacterCount: true)
    }

    // MARK: - 章节扫描

    private func scheduleChapterScan() {
        scanChapters(
            source: storedManuscript,
            delay: .milliseconds(1500),
            updatesCharacterCount: true,
            savesBodyAfter: true
        )
    }

    func rescanChapters() {
        scanChapters(
            source: storedManuscript,
            delay: .zero,
            updatesCharacterCount: true,
            savesBodyAfter: false
        )
    }

    func scanChaptersIfNeeded(
        _ source: String,
        updatesCharacterCount: Bool = false
    ) {
        guard chapters.isEmpty, !source.isEmpty else { return }
        chapterScanGeneration &+= 1
        let token = chapterScanGeneration
        let snapshot = source
        Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) {
                ChapterScanner.scan(snapshot)
            }.value
            guard let self,
                  self.chapterScanGeneration == token,
                  self.chapters.isEmpty,
                  self.storedManuscript == snapshot
            else { return }
            self.chapters = scanned
            if updatesCharacterCount {
                self.manuscriptCharacterCount = snapshot.count
            }
        }
    }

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
                  self.storedManuscript == snapshot
            else { return }
            self.chapters = result.0
            if updatesCharacterCount {
                self.manuscriptCharacterCount = result.1
            }
            if savesBodyAfter {
                self.onRequestBodySave()
            }
        }
    }

    // MARK: - 分页切片读取

    /// 读取正文末尾最多 `maxUTF16` 个 UTF-16 码元，不触发全本解密也不折叠编辑窗口。
    func readManuscriptTail(maxUTF16: Int) -> String {
        guard maxUTF16 > 0 else { return "" }
        if let editorWindow {
            let ns = editorWindow.text as NSString
            if ns.length >= maxUTF16 || editorWindow.startPage == 0 {
                return Self.utf16Suffix(editorWindow.text, maxUTF16: maxUTF16)
            }
            var collected = editorWindow.text
            var collectedLen = ns.length
            var pageIdx = editorWindow.startPage - 1
            while pageIdx >= 0, collectedLen < maxUTF16 {
                guard let page = store.loadBodyPage(projectID, index: pageIdx) else { break }
                collected = page + collected
                collectedLen += (page as NSString).length
                pageIdx -= 1
            }
            return Self.utf16Suffix(collected, maxUTF16: maxUTF16)
        }
        if bodyLoaded {
            return Self.utf16Suffix(storedManuscript, maxUTF16: maxUTF16)
        }
        guard bodyPageCount > 0 else {
            return Self.utf16Suffix(storedManuscript, maxUTF16: maxUTF16)
        }
        var collected = ""
        var collectedLen = 0
        var pageIdx = bodyPageCount - 1
        while pageIdx >= 0, collectedLen < maxUTF16 {
            guard let page = store.loadBodyPage(projectID, index: pageIdx) else { break }
            collected = page + collected
            collectedLen += (page as NSString).length
            pageIdx -= 1
        }
        return Self.utf16Suffix(collected, maxUTF16: maxUTF16)
    }

    /// 按分页切片读取 `>= startOffset` 的正文片段，不拼回整本字符串，也不折叠编辑窗口。
    func readManuscriptPageSlices(
        fromUTF16 startOffset: Int
    ) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        let clampedStart = max(0, startOffset)
        if bodyLoaded {
            return textPageSlices(
                storedManuscript,
                pageBase: 0,
                utf16Base: 0,
                fromUTF16: clampedStart
            )
        }
        if let editorWindow {
            return windowedPageSlices(fromUTF16: clampedStart, window: editorWindow)
        }
        if bodyPageCount > 0 {
            return storedPageSlices(fromUTF16: clampedStart)
        }
        return textPageSlices(
            storedManuscript,
            pageBase: 0,
            utf16Base: 0,
            fromUTF16: clampedStart
        )
    }

    private func textPageSlices(
        _ text: String,
        pageBase: Int,
        utf16Base: Int,
        fromUTF16 clampedStart: Int
    ) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        return FileStore.pageRanges(text).enumerated().compactMap { offset, range in
            let globalStart = utf16Base + range.location
            guard globalStart + range.length > clampedStart else { return nil }
            return (
                pageIndex: pageBase + offset,
                utf16Start: globalStart,
                text: ns.substring(with: range)
            )
        }
    }

    private func windowedPageSlices(
        fromUTF16 clampedStart: Int,
        window: WindowedEditorState
    ) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        var slices: [(pageIndex: Int, utf16Start: Int, text: String)] = []
        for pageIdx in 0..<window.startPage {
            let pageStart = pageStartOffset(for: pageIdx)
            let pageEnd = pageIdx + 1 < window.startPage
                ? pageStartOffset(for: pageIdx + 1)
                : window.start
            guard pageEnd > clampedStart else { continue }
            guard let page = store.loadBodyPage(projectID, index: pageIdx) else { continue }
            guard pageStart + (page as NSString).length > clampedStart else { continue }
            slices.append((pageIndex: pageIdx, utf16Start: pageStart, text: page))
        }
        slices.append(contentsOf: textPageSlices(
            window.text,
            pageBase: window.startPage,
            utf16Base: window.start,
            fromUTF16: clampedStart
        ))
        return slices
    }

    private func storedPageSlices(
        fromUTF16 clampedStart: Int
    ) -> [(pageIndex: Int, utf16Start: Int, text: String)] {
        var slices: [(pageIndex: Int, utf16Start: Int, text: String)] = []
        for pageIdx in 0..<bodyPageCount {
            let pageStart = pageStartOffset(for: pageIdx)
            let pageEnd = pageIdx + 1 < bodyPageCount
                ? pageStartOffset(for: pageIdx + 1)
                : bodyUTF16Length
            guard pageEnd > clampedStart else { continue }
            guard let page = store.loadBodyPage(projectID, index: pageIdx) else { continue }
            guard pageStart + (page as NSString).length > clampedStart else { continue }
            slices.append((pageIndex: pageIdx, utf16Start: pageStart, text: page))
        }
        return slices
    }

    private static func utf16Suffix(_ text: String, maxUTF16: Int) -> String {
        let ns = text as NSString
        guard ns.length > maxUTF16 else { return text }
        let start = UTF16Boundary.alignForward(ns.length - maxUTF16, in: ns)
        return ns.substring(from: start)
    }

    /// 计算两段文本之间的最小 UTF-16 变更区间（零 `[UInt16]` 整书数组分配）。
    static func utf16EditDiff(oldText: String, newText: String) -> (range: NSRange, replacementLength: Int)? {
        let oldNS = oldText as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length
        let minLen = min(oldLen, newLen)

        var prefix = 0
        while prefix < minLen, oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }
        if prefix < minLen {
            prefix = UTF16Boundary.alignBackward(prefix, in: oldNS)
        }

        var oldEnd = oldLen
        var newEnd = newLen
        while oldEnd > prefix, newEnd > prefix, oldNS.character(at: oldEnd - 1) == newNS.character(at: newEnd - 1) {
            oldEnd -= 1
            newEnd -= 1
        }

        let oldEditLength = oldEnd - prefix
        let newEditLength = newEnd - prefix
        guard oldEditLength > 0 || newEditLength > 0 else { return nil }
        return (NSRange(location: prefix, length: oldEditLength), newEditLength)
    }

    private func loadBodyPageRange(_ range: Range<Int>) -> String? {
        var text = ""
        for index in range {
            guard let page = store.loadBodyPage(projectID, index: index) else { return nil }
            text += page
        }
        return text
    }
}
