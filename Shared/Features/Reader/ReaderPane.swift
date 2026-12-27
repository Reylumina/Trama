// 阅读页主界面：全文搜索、显示设置、章节与段落导航及书签管理。

import CoreModelKit
import CoreTextKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 正文按空行切分为段落并通过 `LazyVStack` 惰性渲染，避免一次性渲染全量文本造成卡顿。
/// 章节、搜索命中与书签跳转均换算为段落起始偏移，通过 `scrollPosition` 实现精确定位。
struct ReaderPane: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let session: ProjectSession

    @Environment(\.editorialPalette) private var palette
    @AppStorage(ReaderStorageKey.fontSize) private var fontSize: Double = 17
    @AppStorage(ReaderStorageKey.lineHeight) private var lineHeight: Double = WriterTypography.lineHeight
    @AppStorage private var bookmarkOffset: Int
    @AppStorage private var lastOffset: Int

    @State private var document = ReaderDocument.empty
    /// 当前定位点（UTF-16 偏移），随视口顶部段落滚动更新。
    @State private var position = ReaderPositionState()
    @State private var offsetSaveTask: Task<Void, Never>?
    /// 跳到目标段落起点（通过独立滚动子视图消费，避免每次滚动重绘整页）。
    @State private var scrollTarget = ReaderScrollTarget()
    /// 已构建文档对应的版本与分页模式，切 Tab 回来未变更时跳过重建。
    @State private var builtRevision: Int?
    @State private var builtCanReadByPage: Bool?
    @State private var showSettings = false
    @State private var showChapters = false
    @State private var isExportingBody = false
    @State private var bodyExportDocument = PlainTextFileDocument()
    @State private var bodyExportFilename = "正文.txt"
    @State private var showSearch = false
    @State private var query = ""
    @State private var matches: [ReaderMatch] = []
    @State private var highlightMap: [Int: [NSRange]] = [:]
    @State private var matchIndex = 0
    /// 搜索进行中状态；用于展示加载中视图，避免界面闪烁空结果提示。
    @State private var isSearching = false
    /// 文本排版与切块后台任务，避免阻塞主线程。
    @State private var rebuildTask: Task<Void, Never>?
    @State private var searchTask: Task<Void, Never>?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var pageCacheRevision = 0
    /// 阅读页可见状态；不可见时跳过排版，重新可见时补算。
    @State private var isVisible = false
    /// 首帧至排版完成期间展示加载状态，避免误展示为空状态。
    @State private var isLoadingDocument = true
    /// 章节在正文里的偏移。跟 `document` 一起更新，缓存当前章索引，
    /// 避免在 body 中逐帧扫描章节表。
    @State private var chapterDisplayOffsets: [Int] = []
    /// 当前滚动位置落在第几章。随 `anchorOffset` 更新，body 里只读结果。
    @State private var currentChapterIndex: Int?
    /// 章节标题所在块的起点，随章节偏移一起缓存。
    @State private var chapterStarts: Set<Int> = []

    init(session: ProjectSession) {
        self.session = session
        _bookmarkOffset = AppStorage(
            wrappedValue: -1,
            ReaderStorageKey.bookmark(session.project.id)
        )
        _lastOffset = AppStorage(
            wrappedValue: -1,
            ReaderStorageKey.position(session.project.id)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            readingSurface
            Divider().overlay(Theme.separator)
            ReaderFooterView(position: position, document: document)
        }
        // 搜索面板使用覆盖层展示，不占据正文布局高度。
        .overlay(alignment: .top) {
            searchOverlay
        }
        .background(palette.page.ignoresSafeArea())
        .themeAnimation(Theme.motionLayout, value: showSearch)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                readerMenu
            }
        }
        .onAppear {
            isVisible = true
            prepare()
            #if DEBUG
            applyLaunchPanel()
            #endif
        }
        .onDisappear {
            isVisible = false
            // 页面离开时收起搜索浮层并清理高亮状态。
            showSearch = false
            clearSearchState()
            rebuildTask?.cancel()
            rebuildTask = nil
            searchTask?.cancel()
            searchTask = nil
            prefetchTask?.cancel()
            prefetchTask = nil
            offsetSaveTask?.cancel()
            offsetSaveTask = nil
            lastOffset = anchorOffset
        }
        .onChange(of: showSearch) { _, visible in
            if !visible {
                clearSearchState()
            }
        }
        // 仅在结构性变更（插入、撤销、导入、覆盖恢复）时触发重排，避免逐字编辑时比对全量长文本。
        .onChange(of: session.manuscriptRevision) { _, _ in
            if isVisible { scheduleRebuild() }
        }
        // 章节索引由后台扫描派生，扫描完成后更新映射结果。
        .onChange(of: session.chapters) { _, _ in
            refreshChapterOffsets()
        }
        // 搜索防抖：输入停止 220ms 后执行检索；输入变更或页面销毁时自动取消前置任务。
        .task(id: query) {
            searchTask?.cancel()
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !needle.isEmpty else {
                performSearch()
                return
            }
            isSearching = true
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            performSearch()
        }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .sheet(isPresented: $showChapters) { chaptersSheet }
        .fileExporter(
            isPresented: $isExportingBody,
            document: bodyExportDocument,
            contentType: .plainText,
            defaultFilename: bodyExportFilename
        ) { result in
            handleBodyExportResult(result)
        }
    }

    private func handleBodyExportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            store.feedback.toast = "已导出正文"
        case .failure(let error):
            guard !settingsIsUserCancelled(error) else { return }
            store.feedback.errorMessage = "导出正文失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 浮层与弹窗

    /// 搜索浮层：通过 overlay 挂载，不参与正文排版布局。
    @ViewBuilder
    private var searchOverlay: some View {
        if showSearch {
            ReaderSearchPanel(
                query: $query,
                matches: matches,
                currentIndex: matchIndex,
                isSearching: isSearching,
                onSubmit: { jumpToMatch(0) },
                onPrevious: { stepMatch(-1) },
                onNext: { stepMatch(1) },
                onSelect: { index in jumpToMatch(index) },
                onClose: { showSearch = false }
            )
            .transition(
                reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
            )
        }
    }

    private var settingsSheet: some View {
        DisplaySettingsSheet(
            fontSize: $fontSize,
            lineHeight: $lineHeight
        )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var chaptersSheet: some View {
        ReaderChapterList(
            chapters: session.chapters,
            isLoading: session.chapters.isEmpty && isLoadingDocument,
            currentChapterID: currentChapterID
        ) { chapter in
            jump(to: displayOffset(for: chapter))
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 导航栏菜单

    #if DEBUG
    /// 截图流水线：`-readerPanel display|chapters|search` 直接打开对应面板。
    private func applyLaunchPanel() {
        switch LaunchArguments.readerPanel {
        case "display": showSettings = true
        case "chapters": showChapters = true
        case "search": showSearch = true
        default: break
        }
    }
    #endif

    private var readerMenu: some View {
        Menu {
            if let title = currentChapterTitle {
                Text(title)
                Divider()
            }
            chapterMenuItems
            Divider()
            Button { showSearch = true } label: {
                Label("搜索正文", systemImage: "magnifyingglass")
            }
            bookmarkMenuItems
            Divider()
            Button(action: prepareBodyExport) {
                Label("导出正文…", systemImage: "square.and.arrow.up")
            }
            .disabled(session.manuscriptCharacterCount == 0)
            Button { showSettings = true } label: {
                Label("阅读显示设置", systemImage: "textformat.size")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(Font.subheadline)
                .frame(minWidth: Theme.Layout.hitTarget, minHeight: Theme.Layout.hitTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多阅读操作")
    }

    @ViewBuilder
    private var chapterMenuItems: some View {
        Button { stepChapter(-1) } label: {
            Label("上一章", systemImage: "chevron.backward.2")
        }
        Button { stepChapter(1) } label: {
            Label("下一章", systemImage: "chevron.forward.2")
        }
        Button { showChapters = true } label: {
            Label("目录", systemImage: "list.bullet")
        }
    }

    @ViewBuilder
    private var bookmarkMenuItems: some View {
        Button {
            bookmarkOffset = anchorOffset
            store.feedback.toast = "已在此处加书签"
        } label: {
            Label("在此处加书签", systemImage: "bookmark")
        }
        if bookmarkOffset >= 0 {
            Button { jump(to: bookmarkOffset) } label: {
                Label("跳到书签", systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) {
                bookmarkOffset = -1
                store.feedback.toast = "已清除书签"
            } label: {
                Label("清除书签", systemImage: "trash")
            }
        }
    }

    @MainActor
    private func prepareBodyExport() {
        let title = session.project.title
        let files = store.fileStore
        Task { @MainActor in
            do {
                let plain = try await TextFileCodec.loadExport(
                    manuscriptDoc: session.manuscriptDoc,
                    files: files,
                    format: .plainText
                )
                guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    store.feedback.errorMessage = "当前作品暂无可导出的正文。"
                    return
                }
                bodyExportDocument = PlainTextFileDocument(text: plain)
                bodyExportFilename = TextFileCodec.exportFilename(title: title)
                isExportingBody = true
            } catch {
                store.feedback.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - 正文

    private var readingSurface: some View {
        ReaderScrollContainer(
            document: document,
            position: position,
            scrollTarget: scrollTarget,
            fontSize: CGFloat(fontSize),
            scaledBodyFontSize: scaledBodyFontSize,
            dynamicTypeSize: dynamicTypeSize,
            lineHeight: lineHeight,
            bodyColumnMaxWidth: bodyColumnMaxWidth,
            palette: palette,
            highlightMap: highlightMap,
            currentMatch: matches.indices.contains(matchIndex) ? matches[matchIndex] : nil,
            chapterStarts: chapterStarts,
            isLoadingDocument: isLoadingDocument,
            reduceMotion: reduceMotion,
            pageCacheRevision: pageCacheRevision,
            onBlockChange: { start in
                schedulePrefetch(around: start)
                scheduleOffsetSave(start)
                refreshCurrentChapter()
            }
        )
    }

    /// 设置字号经 Dynamic Type 换算后的实际字号；正文栏宽度据此计算。
    private var scaledBodyFontSize: CGFloat {
        DynamicTypeFont.bodySize(fontSize, dynamicTypeSize: dynamicTypeSize)
    }

    private var bodyColumnMaxWidth: CGFloat {
        ReaderStyle.bodyMaxWidth(size: scaledBodyFontSize)
    }

    // MARK: - 页脚与位置状态

    private var anchorOffset: Int {
        get { position.anchorOffset }
        nonmutating set { position.anchorOffset = newValue }
    }

    private func scheduleOffsetSave(_ offset: Int) {
        offsetSaveTask?.cancel()
        offsetSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            lastOffset = offset
        }
    }

    // MARK: - 章节位置

    private var currentChapter: Chapter? {
        let chapters = session.chapters
        guard !chapters.isEmpty else { return nil }
        guard let index = currentChapterIndex, chapters.indices.contains(index) else {
            return chapters.first
        }
        return chapters[index]
    }

    private var currentChapterID: String? { currentChapter?.id }
    private var currentChapterTitle: String? { currentChapter?.title }

    /// 章节偏移仅在文档重建与章节表变动时计算一次，body 中直接读取缓存。
    private func refreshChapterOffsets() {
        chapterStarts = Set(session.chapters.map(\.location))
        chapterDisplayOffsets = session.chapters.map { displayOffset(for: $0) }
        refreshCurrentChapter()
    }

    /// 当前章节根据滚动锚点计算；仅在滚动或跳转时更新，避免在 body 求值时线性扫描。
    private func refreshCurrentChapter() {
        currentChapterIndex = chapterDisplayOffsets.lastIndex(where: {
            $0 <= anchorOffset + 1
        })
    }

    /// 章节 `location` 为正文 UTF-16 偏移，约束在正文有效范围内。
    private func displayOffset(for chapter: Chapter) -> Int {
        clamp(chapter.location)
    }

    // MARK: - 跳转

    private func stepChapter(_ delta: Int) {
        let offsets = chapterDisplayOffsets
        guard !offsets.isEmpty else {
            store.feedback.toast = "正文里还没扫到章节标题"
            return
        }
        if delta < 0 {
            guard let index = offsets.lastIndex(where: { $0 < anchorOffset - 1 }) else {
                store.feedback.toast = "已经是第一章"
                return
            }
            jump(to: offsets[index])
        } else {
            guard let index = offsets.firstIndex(where: { $0 > anchorOffset + 1 }) else {
                store.feedback.toast = "已经是最后一章"
                return
            }
            jump(to: offsets[index])
        }
    }

    /// 跳转至指定偏移：约束在正文有效范围内，并对齐至所在段落起点。
    private func jump(to offset: Int) {
        guard !document.blocks.isEmpty else { return }
        let index = ReaderLocator.blockIndex(for: clamp(offset), in: document.blocks)
        let start = document.blocks[index].start
        anchorOffset = start
        lastOffset = start
        refreshCurrentChapter()
        // 仅更新滚动请求，由独立滚动子视图消费。
        scrollTarget.request(start, animated: true)
    }

    private func clamp(_ offset: Int) -> Int {
        max(0, min(offset, max(document.length - 1, 0)))
    }

    // MARK: - 搜索

    private func performSearch() {
        searchTask?.cancel()
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, document.length > 0 else {
            matches = []
            highlightMap = [:]
            matchIndex = 0
            isSearching = false
            return
        }
        isSearching = true
        let documentSnapshot = document
        let blocks = document.blocks
        searchTask = Task { @MainActor in
            let found = await documentSnapshot.searchMatches(query: needle)
            guard !Task.isCancelled else { return }
            matches = found
            highlightMap = ReaderSearch.grouped(found, by: blocks)
            matchIndex = 0
            isSearching = false
        }
    }

    private func stepMatch(_ delta: Int) {
        guard !matches.isEmpty else {
            store.feedback.toast = "没有可以跳转的命中"
            return
        }
        var index = matchIndex + delta
        if index < 0 { index = matches.count - 1 }
        if index >= matches.count { index = 0 }
        jumpToMatch(index)
    }

    private func clearSearchState() {
        searchTask?.cancel()
        searchTask = nil
        query = ""
        matches = []
        highlightMap = [:]
        matchIndex = 0
        isSearching = false
    }

    private func schedulePrefetch(around offset: Int) {
        let documentSnapshot = document
        prefetchTask?.cancel()
        prefetchTask = Task { @MainActor in
            await documentSnapshot.prefetchPages(around: offset)
            guard !Task.isCancelled else { return }
            pageCacheRevision &+= 1
        }
    }

    private func jumpToMatch(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        matchIndex = index
        jump(to: matches[index].offset)
    }

    // MARK: - 重建与位置

    private func prepare() {
        let currentRevision = session.manuscriptRevision
        let currentCanReadByPage = session.canReadByPage
        if !document.blocks.isEmpty,
           builtRevision == currentRevision,
           builtCanReadByPage == currentCanReadByPage {
            return
        }
        anchorOffset = max(0, lastOffset)
        if document.blocks.isEmpty { isLoadingDocument = true }
        scheduleRebuild(immediate: true)
    }

    /// 后台异步执行分块与字数统计，避免阻塞主线程。
    private func scheduleRebuild(immediate: Bool = false) {
        rebuildTask?.cancel()
        if document.blocks.isEmpty { isLoadingDocument = true }
        let preferredOffset = anchorOffset
        let delay: Duration = immediate ? .zero : .milliseconds(500)

        rebuildTask = Task { @MainActor in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }

            if let paged = makePagedDocument() {
                document = paged
                applyRebuiltDocument(preferredOffset: preferredOffset)
                return
            }

            let text = session.manuscript
            let rebuilt = await Self.buildDocument(text: text)
            guard !Task.isCancelled else { return }
            document = rebuilt
            applyRebuiltDocument(preferredOffset: preferredOffset)
        }
    }

    private nonisolated static func buildDocument(text: String) async -> ReaderDocument {
        ReaderDocument(text: text)
    }

    /// 分页读取：分块索引读取自 body.meta，滚动时仅解密覆盖到的页。
    private func makePagedDocument() -> ReaderDocument? {
        guard session.canReadByPage, let blocks = session.bodyBlocks else { return nil }
        let readerBlocks = blocks.map { ReaderBlock(start: $0.start, length: $0.length) }
        let fileStore = store.fileStore
        let projectID = session.project.id
        let pageSource = ReaderPageSource(
            pageCount: session.bodyPageCount,
            pageSize: FileStore.bodyPageSize,
            pageStartOffsets: session.bodyPageStartOffsets,
            loader: { index in fileStore.loadBodyPage(projectID, index: index) }
        )
        return ReaderDocument(
            blocks: readerBlocks,
            length: session.bodyUTF16Length,
            characterCount: session.manuscriptCharacterCount,
            pageSource: pageSource
        )
    }

    private func applyRebuiltDocument(preferredOffset: Int) {
        isLoadingDocument = false
        guard !document.blocks.isEmpty else {
            anchorOffset = 0
            matches = []
            highlightMap = [:]
            matchIndex = 0
            isSearching = false
            chapterDisplayOffsets = []
            currentChapterIndex = nil
            return
        }
        let index = ReaderLocator.blockIndex(for: clamp(preferredOffset), in: document.blocks)
        anchorOffset = document.blocks[index].start
        scrollTarget.request(anchorOffset, animated: false)
        schedulePrefetch(around: anchorOffset)
        builtRevision = session.manuscriptRevision
        builtCanReadByPage = session.canReadByPage
        refreshChapterOffsets()
        performSearch()
    }
}

@MainActor
@Observable
private final class ReaderScrollTarget {
    var blockStart: Int?
    var animated = false
    var version = 0

    func request(_ start: Int, animated: Bool) {
        self.blockStart = start
        self.animated = animated
        self.version &+= 1
    }
}

/// 隔离高频 `scrolledBlockStart` 状态，防止滚动时重绘外层 `ReaderPane`。
private struct ReaderScrollContainer: View {
    let document: ReaderDocument
    let position: ReaderPositionState
    let scrollTarget: ReaderScrollTarget
    let fontSize: CGFloat
    let scaledBodyFontSize: CGFloat
    let dynamicTypeSize: DynamicTypeSize
    let lineHeight: Double
    let bodyColumnMaxWidth: CGFloat
    let palette: EditorialPalette
    let highlightMap: [Int: [NSRange]]
    let currentMatch: ReaderMatch?
    let chapterStarts: Set<Int>
    let isLoadingDocument: Bool
    let reduceMotion: Bool
    let pageCacheRevision: Int
    let onBlockChange: (Int) -> Void

    @State private var scrolledBlockStart: Int?
    @State private var pendingRestoreTarget: Int?

    var body: some View {
        let _ = pageCacheRevision
        ScrollView {
            LazyVStack(
                alignment: .leading,
                spacing: Theme.Layout.paragraphSpacing(
                    fontSize: scaledBodyFontSize,
                    lineHeight: lineHeight
                )
            ) {
                if document.blocks.isEmpty {
                    if isLoadingDocument {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Theme.Spacing.xxl)
                    } else {
                        EmptyStateView(symbol: "doc.text", title: "暂无正文")
                            .frame(maxWidth: .infinity)
                    }
                }
                ForEach(document.blocks) { block in
                    ReaderParagraphView(
                        text: document.text(for: block),
                        fontSize: fontSize,
                        lineHeight: lineHeight,
                        palette: palette,
                        highlights: highlightMap[block.start] ?? [],
                        current: currentHighlight(in: block),
                        isHeading: chapterStarts.contains(block.start),
                        dynamicTypeSize: dynamicTypeSize
                    )
                    .equatable()
                    .id(block.start)
                }
            }
            .scrollTargetLayout()
            // 每行不超过 36 个汉字：正文栏封顶后居中。
            .frame(maxWidth: bodyColumnMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Layout.readingMargin)
            .padding(.vertical, Theme.Spacing.l)
        }
        .background(ReaderStyle.page(for: palette))
        .scrollDismissesKeyboard(.interactively)
        .scrollIndicators(.hidden)
        .softScrollEdge()
        .scrollPosition(id: $scrolledBlockStart, anchor: .top)
        .onChange(of: scrollTarget.version) { _, _ in
            guard let target = scrollTarget.blockStart else { return }
            pendingRestoreTarget = target
            if scrollTarget.animated {
                withAnimation(Theme.motion(Theme.motionSelection, reduceMotion: reduceMotion)) {
                    scrolledBlockStart = target
                }
            } else {
                scrolledBlockStart = target
            }
        }
        .onChange(of: scrolledBlockStart) { _, start in
            guard let start else { return }
            if let pending = pendingRestoreTarget {
                if start == pending {
                    pendingRestoreTarget = nil
                } else {
                    // 忽略程序化跳转落地前的初始布局回调（如 block 0），避免覆盖已保存的阅读位置。
                    return
                }
            }
            guard start != position.anchorOffset else { return }
            position.anchorOffset = start
            onBlockChange(start)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func currentHighlight(in block: ReaderBlock) -> NSRange? {
        guard let match = currentMatch else { return nil }
        let start = match.offset - block.start
        guard start >= 0, start < block.length else { return nil }
        let length = min(match.length, block.length - start)
        guard length > 0 else { return nil }
        return NSRange(location: start, length: length)
    }
}

@MainActor
@Observable
private final class ReaderPositionState {
    var anchorOffset = 0
}

private struct ReaderFooterView: View {
    let position: ReaderPositionState
    let document: ReaderDocument

    @Environment(\.editorialPalette) private var palette

    var body: some View {
        VStack(spacing: Theme.Spacing.s) {
            readingProgressBar
            HStack(spacing: Theme.Spacing.s) {
                Text(positionLabel)
                    .font(Theme.numeric)
                    .foregroundStyle(.secondary)
                if !document.blocks.isEmpty {
                    Text("\(document.characterCount.formatted()) 字")
                        .font(Theme.numeric)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.s)
    }

    private var readingProgressBar: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Theme.separator)
            Capsule()
                .fill(palette.accent)
                .scaleEffect(x: max(0, min(1, readingProgress)), y: 1, anchor: .leading)
        }
        .frame(height: Theme.Layout.progressBarHeight)
        .accessibilityHidden(true)
    }

    private var readingProgress: Double {
        let total = document.blocks.count
        guard total > 0 else { return 0 }
        return min(max(Double(currentBlockNumber) / Double(total), 0), 1)
    }

    private var positionLabel: String {
        guard !document.blocks.isEmpty else { return "暂无正文" }
        return "第 \(currentBlockNumber.formatted())/\(document.blocks.count.formatted()) 段"
    }

    private var currentBlockNumber: Int {
        guard !document.blocks.isEmpty else { return 0 }
        return ReaderLocator.blockIndex(for: position.anchorOffset, in: document.blocks) + 1
    }
}
