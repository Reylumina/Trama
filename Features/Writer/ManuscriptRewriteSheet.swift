// 正文选区改写弹层。
//
// 选中文本 → 输入改写提示 → 流式或一次性生成 → 定向替换选区，不改动其余正文与对话记录。

import SwiftUI

struct ManuscriptRewriteSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @Bindable var session: ProjectSession
    let range: NSRange
    let selectedText: String
    @Binding var cursor: Int

    @State private var instruction: String
    @State private var result = ""
    /// 流式增量缓冲区，以约 60ms 间隔批量刷新至结果视图，降低排版开销。
    @State private var streamBuffer = ""
    @State private var lastFlush = Date.distantPast
    @State private var isRunning = false
    @State private var errorText: String?
    @State private var task: Task<Void, Never>?
    /// 改写任务执行标识：中断并快速重启时，防止旧任务回调覆盖新状态。
    @State private var runID = UUID()
    /// 有草稿或结果时关闭前确认放弃。
    @State private var showDiscardConfirm = false

    init(
        session: ProjectSession,
        range: NSRange,
        selectedText: String,
        cursor: Binding<Int>,
        initialInstruction: String = ""
    ) {
        self.session = session
        self.range = range
        self.selectedText = selectedText
        self._cursor = cursor
        self._instruction = State(initialValue: initialInstruction)
    }

    private var trimmedResult: String {
        result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasUnsavedWork: Bool {
        !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !trimmedResult.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(selectedText)
                        .font(Theme.reply)
                        .lineLimit(5)
                        .foregroundStyle(.secondary)
                    Text("\(selectedText.count.formatted()) 字")
                        .font(Font.caption)
                        .foregroundStyle(.tertiary)
                } header: {
                    AppSectionHeader(title: "选中的正文")
                }

                Section {
                    AppTextArea(
                        title: "具体要求",
                        text: $instruction,
                        placeholder: "更克制、更具体",
                        minLines: 2,
                        maxLines: 4
                    )

                    quickChipsStrip
                } header: {
                    AppSectionHeader(title: "改写要求")
                }

                if !result.isEmpty || isRunning || errorText != nil {
                    Section {
                        resultSection
                    } header: {
                        AppSectionHeader(title: "改写结果")
                    }
                }
            }
            .navigationTitle("改写选中正文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancelTapped() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    toolbarConfirmButton
                }
            }
            // 存在未保存内容或任务运行中时禁用手势下滑，需通过明确的取消操作并进行二次确认。
            .interactiveDismissDisabled(hasUnsavedWork || isRunning)
            .alert(
                "放弃这次改写？",
                isPresented: $showDiscardConfirm
            ) {
                Button("放弃", role: .destructive) { close() }
                Button("继续编辑", role: .cancel) {}
            }
            .onDisappear {
                task?.cancel()
            }
        }
    }

    private var quickChipsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.s) {
                quickChip("更简洁", "在不删减有效信息的前提下精简语句，去除空泛修饰。")
                quickChip("更有画面感", "将抽象概括改写为可感知的动作、声音与环境细节，避免堆砌形容词。")
                quickChip("更像对话", "使对白更自然克制、富有潜台词，不借台词直白解释情绪。")
                quickChip("只修病句", "仅修正语病、错别字与指代不清，最大程度保留原句。")
            }
            .padding(.vertical, Theme.Spacing.xs)
        }
    }

    @ViewBuilder
    private var toolbarConfirmButton: some View {
        if isRunning {
            Button("停止") { stop() }
        } else if trimmedResult.isEmpty {
            Button("开始改写") { start() }
                .disabled(selectedText.isEmpty)
        } else {
            Button("替换选区") { apply() }
        }
    }

    // MARK: - 结果区

    @ViewBuilder
    private var resultSection: some View {
        if isRunning {
            AppStatusLine(kind: .progress, text: "正在改写…")
        }

        if !result.isEmpty {
            TextEditor(text: $result)
                .font(Theme.reply)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 180)
                .disabled(isRunning)
        }

        if let errorText {
            AppStatusLine(kind: .failure, text: errorText)
        }
    }

    // MARK: - 快捷要求

    private func quickChip(_ title: String, _ prompt: String) -> some View {
        Button(title) {
            appendPrompt(prompt)
        }
        .font(Font.caption)
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    /// 快捷指令采用追加模式，支持多项指令组合与后续手动编辑。
    private func appendPrompt(_ prompt: String) {
        let current = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else {
            instruction = prompt
            return
        }
        guard !current.contains(prompt) else { return }
        instruction = current + "\n" + prompt
    }

    // MARK: - 流式改写

    private func start() {
        guard !isRunning else { return }
        errorText = nil
        result = ""
        streamBuffer = ""
        lastFlush = .distantPast
        isRunning = true
        let thisRun = UUID()
        runID = thisRun

        task = Task { @MainActor in
            defer {
                if runID == thisRun {
                    isRunning = false
                }
            }
            do {
                guard let provider = store.settings.activeProvider else {
                    throw LLMError.notConfigured
                }
                let client = try store.clientForActiveProvider()
                let rewriteMessages = ContextOrchestrator.buildRewritePrompt(
                    workspace: session.narrativeState,
                    manuscript: session.manuscript,
                    range: range,
                    selection: selectedText,
                    instruction: instruction,
                    settings: store.settings
                )
                let request = LLMRequest(
                    model: provider.resolvedModel,
                    messages: rewriteMessages,
                    stream: true,
                    temperature: provider.temperature,
                    maxTokens: max(1_024, min(provider.maxTokens, 8_192)),
                    thinkingIntent: .disabled
                )

                if store.settings.streamByDefault && provider.stream {
                    for try await event in client.stream(request) {
                        try Task.checkCancellation()
                        guard runID == thisRun else { return }
                        guard case .delta(let text) = event else { continue }
                        streamBuffer += text
                        let now = Date()
                        guard now.timeIntervalSince(lastFlush) >= 0.06 else { continue }
                        result = streamBuffer
                        lastFlush = now
                    }
                    guard runID == thisRun else { return }
                    if result != streamBuffer {
                        result = streamBuffer
                    }
                } else {
                    let complete = try await client.complete(request)
                    guard runID == thisRun else { return }
                    result = complete
                    streamBuffer = complete
                }
            } catch {
                if error.isLLMCancellation { return }
                guard runID == thisRun else { return }
                errorText = error.localizedDescription
            }
        }
    }

    private func stop() {
        runID = UUID()
        task?.cancel()
        task = nil
        isRunning = false
    }

    /// 「取消」：有草稿或结果时先确认放弃，否则直接关。
    private func cancelTapped() {
        if hasUnsavedWork || isRunning {
            showDiscardConfirm = true
        } else {
            close()
        }
    }

    private func close() {
        task?.cancel()
        task = nil
        dismiss()
    }

    private func apply() {
        let replacement = trimmedResult
        guard !replacement.isEmpty else { return }
        let ns = session.manuscript as NSString
        guard range.location >= 0,
              range.length >= 0,
              range.location + range.length <= ns.length
        else {
            errorText = "选区已失效"
            return
        }

        let updated = ns.replacingCharacters(in: range, with: replacement)
        // updateManuscript 内部已执行一次 adjustOffsetsForManuscriptEdit，此处仅清空过期的文风检查缓存。
        session.updateManuscript(updated)
        if var workspace = session.narrativeState {
            workspace.latestStyleLint = nil
            let knownEntities = workspace.currentState().entityPages.values.sorted { $0.id < $1.id }
            let pageIndex = max(0, range.location / max(1, FileStore.bodyPageSize))
            AnchorExtractor.appendPage(
                replacement,
                pageIndex: pageIndex,
                baseUTF16Offset: range.location,
                knownEntities: knownEntities,
                to: &workspace.anchorIndex
            )
            session.noteNarrativeStateUpdated(workspace)
        }
        session.noteManuscriptEdited()
        session.saveNow()
        cursor = range.location + (replacement as NSString).length
        dismiss()
    }
}
