// 正文页：以阅读为主，按需切换编辑。
//
// 创作界面采用单栏布局，正文视图独立承载。
// 阅读状态不唤起键盘，切换至编辑状态时激活第一响应者，退出编辑立即保存并更新只读视图。

import CoreModelKit
import CoreTextKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ManuscriptReaderSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.editorialPalette) private var palette
    @AppStorage(ReaderStorageKey.lineHeight) private var lineHeight: Double = WriterTypography.lineHeight

    @Bindable var session: ProjectSession
    @Binding var cursor: Int
    let onCursorInteraction: () -> Void

    private struct RewritePayload: Identifiable {
        let id = UUID()
        let range: NSRange
        let text: String
    }

    @State private var editing = false
    @State private var scrollRequest: ManuscriptScrollRequest?
    @State private var showChapters = false
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var rewritePayload: RewritePayload?
    /// 正文编辑器的撤销栈状态：编辑时 ⋯ 菜单里的「撤销 / 重做」跟着它变。
    @State private var undoState: WriterUndoState?
    @State private var editorFlusher = ManuscriptTextEditorFlusher()
    @State private var isExportingBody = false
    @State private var isImportingBody = false
    @State private var bodyExportDocument = PlainTextFileDocument()
    @State private var bodyExportFilename = "正文.txt"
    @State private var bodyExportContentType: UTType = .plainText
    @State private var pendingBodyImport: PendingBodyImport?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if showsWindowBanner {
                    windowBanner
                }

                editorView

                if selection.length > 0 {
                    rewriteBar
                }

                Divider().overlay(Theme.separator)

                bottomBar
            }
            .pageBackground()
            .navigationTitle("正文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { readerToolbar }
            .sheet(isPresented: $showChapters) {
                WriterChaptersSheet(
                    chapters: session.payload.chapters,
                    totalLength: session.manuscriptLength,
                    currentChapterID: currentChapter?.id
                ) { chapter in
                    jump(to: chapter)
                }
            }
            .sheet(item: $rewritePayload, onDismiss: rewriteDidDismiss) { payload in
                ManuscriptRewriteSheet(
                    session: session,
                    range: payload.range,
                    selectedText: payload.text,
                    cursor: $cursor
                )
            }
            .navigationDestination(item: $pendingBodyImport) { pending in
                BodyImportConfirmPage(pending: pending) {
                    performBodyImport(pending)
                }
            }
            .fileExporter(
                isPresented: $isExportingBody,
                document: bodyExportDocument,
                contentType: bodyExportContentType,
                defaultFilename: bodyExportFilename,
                onCompletion: handleExportResult
            )
            .onAppear {
                session.beginWindowedEditing()
                let length = session.editorLength
                if cursor < 0 || cursor > length {
                    cursor = length
                }
                scrollRequest = ManuscriptScrollRequest(
                    location: session.editorLocalCursor(max(0, cursor))
                )
            }
            .onDisappear {
                if editing {
                    finishEditing()
                }
            }
            .fileImporter(
                isPresented: $isImportingBody,
                allowedContentTypes: TextFileCodec.importContentTypes
            ) { result in
                switch result {
                case .failure(let error):
                    guard !settingsIsUserCancelled(error) else { return }
                    store.feedback.errorMessage = "读取正文失败：\(error.localizedDescription)"
                case .success(let url):
                    Task { @MainActor in
                        await loadImportedBody(from: url)
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: editing)
        }
    }

    private var editorView: some View {
        let scaledFontSize = DynamicTypeFont.bodySize(
            store.settings.bodyFontSize,
            dynamicTypeSize: dynamicTypeSize
        )
        return ManuscriptTextEditor(
            text: session.editorText,
            cursor: editorCursor,
            scrollRequest: scrollRequest,
            fontSize: scaledFontSize,
            lineHeight: lineHeight,
            revision: session.manuscriptRevision,
            isEditable: editing,
            flusher: editorFlusher,
            onTextEdit: { updated, range, replacementLength in
                session.updateEditorText(
                    updated,
                    editedRange: range,
                    replacementUTF16Length: replacementLength
                )
            },
            onCursorInteraction: onCursorInteraction,
            onSelectionChange: { selection = $0 },
            onUndoManagerReady: { manager in
                guard let manager else { return }
                undoState = WriterUndoState(manager: manager)
            }
        )
        .frame(maxWidth: WriterTypography.bodyMaxWidth(size: scaledFontSize))
        .frame(maxWidth: .infinity)
    }

    private func handleExportResult(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            store.feedback.toast = "已导出正文"
        case .failure(let error):
            guard !settingsIsUserCancelled(error) else { return }
            store.feedback.errorMessage = "导出正文失败：\(error.localizedDescription)"
        }
    }

    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("关闭") { close() }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(editing ? "完成编辑" : "编辑") {
                toggleEditing()
            }
        }
        if editing, let undoState {
            // 编辑器的逐字撤销登记在 UITextView 自己的栈上；无聚焦时摇一摇与 ⌘Z 不一定触发。
            ToolbarItem(placement: .topBarTrailing) {
                undoMenu(undoState)
            }
        }
    }

    private func undoMenu(_ undoState: WriterUndoState) -> some View {
        Menu {
            Button {
                undoState.undo()
            } label: {
                Label(undoState.undoTitle, systemImage: "arrow.uturn.backward")
            }
            .disabled(!undoState.canUndo)

            Button {
                undoState.redo()
            } label: {
                Label(undoState.redoTitle, systemImage: "arrow.uturn.forward")
            }
            .disabled(!undoState.canRedo)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("撤销与重做")
    }

    // MARK: - 窗口提示

    private var showsWindowBanner: Bool {
        session.isWindowEditing && session.editorWindowStart > 0
    }

    /// 仅加载尾部窗口时展示提示横幅，避免误认为正文截断，并提供前续内容加载入口。
    private var windowBanner: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "text.line.first.and.arrowtriangle.forward")
                .font(Font.caption)
                .foregroundStyle(.secondary)
            Text("正文较长，当前只载入末段")
                .font(Font.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: Theme.Spacing.s)
            Button("加载更早") {
                loadEarlier()
            }
            .font(Font.footnote.weight(.semibold))
            .frame(minHeight: Theme.Layout.controlHeight)
            .accessibilityHint("把更早的正文载入编辑器")
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.xs)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider().overlay(Theme.separator)
        }
    }

    // MARK: - 底栏

    /// 底栏只放章节与字数：撤销/重做不再占常驻按钮，
    /// 走系统 `UndoManager`（⌘Z / ⇧⌘Z、摇一摇、编辑菜单）。
    private var bottomBar: some View {
        HStack(spacing: Theme.Spacing.s) {
            chapterButton
            bodyFileMenu
            Spacer(minLength: Theme.Spacing.s)
            Text("\(session.manuscriptCharacterCount.formatted()) 字")
                .font(Theme.numericSmall)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.s)
    }

    private var editorCursor: Binding<Int> {
        Binding(
            get: { session.editorLocalCursor(cursor) },
            set: { cursor = session.editorGlobalCursor($0) }
        )
    }

    private var chapterButton: some View {
        Button {
            showChapters = true
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Text(currentChapter?.title ?? "正文")
                    .font(Font.subheadline)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
            }
        }
        .buttonStyle(.plain)
        .disabled(session.payload.chapters.isEmpty)
    }

    private var bodyFileMenu: some View {
        Menu {
            Button {
                pickBodyImport()
            } label: {
                Label("导入 TXT / Markdown…", systemImage: "square.and.arrow.down")
            }
            Button {
                prepareBodyExport(.markdown)
            } label: {
                Label("导出 Markdown (.md)…", systemImage: "square.and.arrow.up")
            }
            Button {
                prepareBodyExport(.plainText)
            } label: {
                Label("导出纯文本 (.txt)…", systemImage: "square.and.arrow.up")
            }
        } label: {
            Label("导入导出", systemImage: "doc.on.doc")
                .font(Font.subheadline)
                .frame(minHeight: Theme.Layout.controlHeight)
        }
        .disabled(editing)
    }

    // MARK: - 改写

    private var rewriteBar: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "wand.and.stars")
                .font(Font.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
            Text("已选 \(selection.length) 字")
                .font(Font.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.s)
            Button {
                openRewrite()
            } label: {
                Label("改写选区", systemImage: "sparkles")
                    .font(Font.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.s)
        .background(.bar)
    }

    private func openRewrite() {
        if editing { editorFlusher.flush() }
        let ns = session.editorText as NSString
        guard selection.length > 0,
              selection.location >= 0,
              selection.location + selection.length <= ns.length
        else { return }
        let globalRange = NSRange(
            location: session.editorGlobalCursor(selection.location),
            length: selection.length
        )
        rewritePayload = RewritePayload(
            range: globalRange,
            text: ns.substring(with: selection)
        )
    }

    /// 重写面板关闭后清理选区状态，并将光标移动至相应位置滚动至视口。
    private func rewriteDidDismiss() {
        selection = NSRange(location: 0, length: 0)
        rewritePayload = nil
        scrollRequest = ManuscriptScrollRequest(
            location: session.editorLocalCursor(max(0, cursor))
        )
    }

    // MARK: - 章节与编辑态

    private var currentChapter: Chapter? {
        let chapters = session.payload.chapters
        guard !chapters.isEmpty else { return nil }
        return chapters.last(where: { $0.location <= cursor }) ?? chapters.first
    }

    private func toggleEditing() {
        if editing {
            finishEditing()
        } else {
            editing = true
            onCursorInteraction()
        }
        if !editing {
            selection = NSRange(location: 0, length: 0)
        }
    }

    private func finishEditing() {
        editorFlusher.flush()
        session.saveNow()
        session.finishWindowEditing()
        session.noteManuscriptEdited()
        editing = false
        KeyboardSupport.dismiss()
    }

    private func close() {
        if editing {
            finishEditing()
        }
        dismiss()
    }

    private func jump(to chapter: Chapter) {
        if editing { editorFlusher.flush() }
        KeyboardSupport.dismiss()
        selection = NSRange(location: 0, length: 0)
        session.reloadEditorWindow(containing: chapter.location)
        cursor = chapter.location
        scrollRequest = ManuscriptScrollRequest(
            location: session.editorLocalCursor(chapter.location)
        )
        onCursorInteraction()
    }

    /// 窗口只覆盖书末；向前扩一页，保持编辑器内存有界。
    private func loadEarlier() {
        guard session.isWindowEditing, session.editorWindowStart > 0 else { return }
        if editing { editorFlusher.flush() }
        KeyboardSupport.dismiss()
        let target = max(0, session.editorWindowStart - 1)
        session.reloadEditorWindow(containing: target)
        cursor = target
        scrollRequest = ManuscriptScrollRequest(
            location: session.editorLocalCursor(target)
        )
        onCursorInteraction()
    }

    // MARK: - TXT / Markdown 导入导出

    private func pickBodyImport() {
        isImportingBody = true
    }

    @MainActor
    private func loadImportedBody(from url: URL) async {
        do {
            let text = try await BodyImportReader.read(from: url)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                store.feedback.errorMessage = "这个文件没有正文内容。"
                return
            }
            pendingBodyImport = PendingBodyImport(
                filename: url.lastPathComponent,
                text: text
            )
        } catch {
            store.feedback.errorMessage = "读取正文失败：\(error.localizedDescription)"
        }
    }

    private func performBodyImport(_ pending: PendingBodyImport) {
        session.replaceManuscript(pending.text)
        cursor = 0
        selection = NSRange(location: 0, length: 0)
        editing = false
        scrollRequest = ManuscriptScrollRequest(location: 0)
        onCursorInteraction()
        store.feedback.toast = "已导入正文，共 \(pending.text.count.formatted()) 字"
    }

    @MainActor
    private func prepareBodyExport(_ format: BodyExportFormat) {
        let title = session.project.title
        let files = store.fileStore
        Task { @MainActor in
            do {
                let output = try await TextFileCodec.loadExport(
                    manuscriptDoc: session.manuscriptDoc,
                    files: files,
                    format: format
                )
                guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    store.feedback.errorMessage = "当前作品暂无可导出的正文。"
                    return
                }
                bodyExportDocument = PlainTextFileDocument(text: output)
                bodyExportFilename = TextFileCodec.exportFilename(title: title, format: format)
                bodyExportContentType = format.contentType
                isExportingBody = true
            } catch {
                store.feedback.errorMessage = error.localizedDescription
            }
        }
    }
}
