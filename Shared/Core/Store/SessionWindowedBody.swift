import CoreModelKit
import CoreTextKit
import Foundation

/// 窗口编辑状态：仅保留正文末尾指定页数，起止均对齐分页边界。
struct WindowedEditorState {
    var startPage: Int
    var start: Int
    var text: String
    var prefixCharacterCount: Int
    var totalLength: Int
}

/// 窗口正文编辑引擎的宿主契约：提供分页元数据、正文载荷与持久化入口。
@MainActor
protocol WindowedManuscriptSession: AnyObject {
    associatedtype Payload: StorableProjectPayload

    var project: Project { get set }
    var payload: Payload { get set }
    var store: FileStore { get }
    var isReadOnly: Bool { get set }
    var manuscriptRevision: Int { get set }
    var manuscriptCharacterCount: Int { get set }
    var bodyLoaded: Bool { get set }
    var bodyDirty: Bool { get set }
    var bodyBlocks: [BodyBlock]? { get }
    var lastSavedManuscript: String? { get set }
    var isPayloadSaveInFlight: Bool { get }
    var bodyPageCount: Int { get }
    var bodyUTF16Length: Int { get }
    var bodyPageStartOffsets: [Int] { get }
    var editorWindow: WindowedEditorState? { get set }
    var chapterScanGeneration: Int { get set }
    var onSaveError: ((String) -> Void)? { get set }

    func loadManuscriptIfNeeded()
    func updateManuscript(_ text: String)
    func adjustOffsetsForManuscriptEdit(oldText: String, newText: String, baseOffset: Int)
    func scheduleBodySave()
    func scanChaptersIfNeeded(_ source: String, updatesCharacterCount: Bool)
    func didMutateManuscriptContent()
    func didApplyManuscriptRewrite(range: NSRange, replacement: String)
}

extension WindowedManuscriptSession {
    func didMutateManuscriptContent() {}

    func didApplyManuscriptRewrite(range: NSRange, replacement: String) {}
}

/// 正文分页窗口编辑与分页读取引擎。
///
/// 集中维护窗口编辑状态、全文按需解密与按页切片读取逻辑。
extension WindowedManuscriptSession {

    var isWindowEditing: Bool { editorWindow != nil }

    /// 窗口在全文中的 UTF-16 起点；window 模式下光标要按它换算。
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

    func editorLocalCursor(_ global: Int) -> Int {
        guard let editorWindow else { return global }
        return min(max(global - editorWindow.start, 0), (editorWindow.text as NSString).length)
    }

    func editorGlobalCursor(_ local: Int) -> Int {
        guard let editorWindow else { return local }
        return editorWindow.start + local
    }

    /// 进入全屏编辑前只解密尾部两页；缺少分页元数据时回退全文。
    func beginWindowedEditing() {
        guard editorWindow == nil, !bodyLoaded else { return }
        guard let meta = store.loadBodyMeta(project.id),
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

    func updateEditorText(_ text: String) {
        guard var window = editorWindow else {
            updateManuscript(text)
            return
        }
        let previousText = window.text
        window.text = text
        window.totalLength = window.start + (text as NSString).length
        editorWindow = window
        adjustOffsetsForManuscriptEdit(oldText: previousText, newText: text, baseOffset: window.start)
        didMutateManuscriptContent()
        bodyDirty = true
        manuscriptCharacterCount = window.prefixCharacterCount + text.count
        scheduleBodySave()
    }

    /// 章节跳到窗口之前时，把窗口起点扩到目标页；终点仍是书末。
    func reloadEditorWindow(containing offset: Int) {
        guard let current = editorWindow,
              let meta = store.loadBodyMeta(project.id),
              meta.pageCount > 0
        else {
            beginWindowedEditing()
            return
        }
        let pageCount = meta.pageCount
        let targetPage = min(meta.pageIndex(forUTF16Offset: offset), pageCount - 1)
        guard targetPage < current.startPage else { return }
        // 只从磁盘补读前面新增的页，保留当前窗口里尚未落盘的编辑内容。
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
        // 窗口文本内容更新，通知编辑器重新加载。
        manuscriptRevision += 1
    }

    /// 编辑器退出时扫一遍窗口里的章节；全文不拼回来。
    func finishWindowEditing() {
        guard let window = editorWindow else { return }
        let snapshot = window.text
        let windowStart = window.start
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
            let prefix = self.payload.chapters.filter { $0.location < windowStart }
            let shifted = scanned.map {
                Chapter(title: $0.title, location: $0.location + windowStart)
            }
            self.payload.chapters = prefix + shifted
            self.scheduleBodySave()
        }
    }

    /// 外部需要整本正文时，只补读窗口之前的分页并拼回全文，避免与 `saveBodyWindow` 争抢磁盘全本读取。
    private func collapseEditorWindow() {
        guard let window = editorWindow else { return }
        let prefix: String
        if window.startPage > 0 {
            guard let loadedPrefix = loadBodyPageRange(0..<window.startPage) else {
                isReadOnly = true
                onSaveError?("正文前序分页读取失败，已切换只读以防止数据覆盖")
                return
            }
            prefix = loadedPrefix
        } else {
            prefix = ""
        }
        let full = prefix + window.text
        payload.manuscript = full
        didMutateManuscriptContent()
        bodyLoaded = true
        bodyDirty = true
        editorWindow = nil
        lastSavedManuscript = nil
        manuscriptCharacterCount = full.count
        // 退出窗口模式后绑定数据源切回全文，通知 UITextView 重新加载内容。
        manuscriptRevision += 1
        scheduleBodySave()
    }

    /// 阅读页分页来源是否可用。一旦正在窗口编辑、待落盘或刚进入全文态就回退全文，
    /// 避免拿旧块索引去切正在重写的新页。
    var canReadByPage: Bool {
        !bodyLoaded
            && editorWindow == nil
            && !bodyDirty
            && !isPayloadSaveInFlight
            && bodyPageCount > 0
            && !(bodyBlocks?.isEmpty ?? true)
    }

    /// 阅读页单页解密。只在主线程、按需调用。
    func bodyPage(_ index: Int) -> String? {
        store.loadBodyPage(project.id, index: index)
    }

    func pageStartOffset(for pageIndex: Int) -> Int {
        if bodyPageStartOffsets.indices.contains(pageIndex) {
            return bodyPageStartOffsets[pageIndex]
        }
        return max(0, pageIndex) * FileStore.bodyPageSize
    }

    /// 按需解密正文。打开书时不会调用；编辑器、阅读器、拼提示词前调用。
    func loadManuscriptIfNeeded() {
        if editorWindow != nil {
            collapseEditorWindow()
            return
        }
        guard !bodyLoaded else { return }
        let text: String
        switch store.loadBodyResult(project.id) {
        case .loaded(let doc):
            text = doc.text
        case .missing:
            text = payload.manuscript
        case .corrupted:
            isReadOnly = true
            onSaveError?("「\(project.title)」的正文无法解密或页文件缺失，已按只读打开，当前修改不会写回磁盘。")
            return
        case .keyUnavailable:
            isReadOnly = true
            onSaveError?("系统钥匙串暂时不可用，「\(project.title)」的正文已按只读打开，请解锁设备后重试。")
            return
        }
        payload.manuscript = text
        didMutateManuscriptContent()
        bodyLoaded = true
        manuscriptCharacterCount = text.count
        if payload.chapters.isEmpty, !text.isEmpty {
            scanChaptersIfNeeded(text, updatesCharacterCount: false)
        }
    }

    /// 正文文本。首次访问会同步解密；视图层应优先在 task/action 里调用。
    var manuscript: String {
        loadManuscriptIfNeeded()
        return payload.manuscript
    }

    /// 正文 UTF-16 长度。正文未加载时读项目元数据，不碰密文。
    var manuscriptLength: Int {
        if let editorWindow { return editorWindow.totalLength }
        if bodyLoaded { return (payload.manuscript as NSString).length }
        return bodyUTF16Length
    }

    /// 正文 UTF-16 长度（不触发全本解密，也不折叠编辑窗口）。
    var manuscriptUTF16Length: Int {
        manuscriptLength
    }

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
                guard let page = store.loadBodyPage(project.id, index: pageIdx) else { break }
                collected = page + collected
                collectedLen += (page as NSString).length
                pageIdx -= 1
            }
            return Self.utf16Suffix(collected, maxUTF16: maxUTF16)
        }
        if bodyLoaded {
            return Self.utf16Suffix(payload.manuscript, maxUTF16: maxUTF16)
        }
        guard bodyPageCount > 0 else {
            return Self.utf16Suffix(payload.manuscript, maxUTF16: maxUTF16)
        }
        var collected = ""
        var collectedLen = 0
        var pageIdx = bodyPageCount - 1
        while pageIdx >= 0, collectedLen < maxUTF16 {
            guard let page = store.loadBodyPage(project.id, index: pageIdx) else { break }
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
                payload.manuscript,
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
            payload.manuscript,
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
            guard let page = store.loadBodyPage(project.id, index: pageIdx) else { continue }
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
            guard let page = store.loadBodyPage(project.id, index: pageIdx) else { continue }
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

    private func loadBodyPageRange(_ range: Range<Int>) -> String? {
        var text = ""
        for index in range {
            guard let page = store.loadBodyPage(project.id, index: index) else { return nil }
            text += page
        }
        return text
    }
}
