// 语料收集库的弹窗与 AI 提取面板：负责路由分发及从粘贴文本中提取结构化语料。

import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import SwiftUI

struct CorpusSheetDestination: View {
    let sheet: CorpusPane.CorpusSheet
    let store: AppStore
    let activeLibrary: CorpusLibrary?
    @Binding var activeLibraryID: String?
    let onUpsert: (CorpusEntry) -> Void
    let onSaveLibrary: (CorpusLibrary) -> Void

    var body: some View {
        switch sheet {
        case .newEntry:
            CorpusEntryEditor(
                entry: CorpusEntry(source: "手动录入", title: "", text: ""),
                isNew: true,
                onSave: onUpsert
            )
        case .edit(let entry):
            CorpusEntryEditor(
                entry: entry,
                isNew: false,
                onSave: onUpsert
            )
        case .libraryManager:
            CorpusLibrarySheet(store: store, activeLibraryID: $activeLibraryID)
        case .extract:
            if let library = activeLibrary {
                CorpusExtractSheet(store: store, library: library, onCommit: onSaveLibrary)
            }
        }
    }
}

/// 从粘贴片段中按筛选规则调用模型提取语料（`PromptComposer.corpusMessages`）。
struct CorpusExtractSheet: View {
    let store: AppStore
    let library: CorpusLibrary
    let onCommit: (CorpusLibrary) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rules: String
    @State private var sourceText = ""
    @State private var isRunning = false
    @State private var errorText: String?
    @State private var extractTask: Task<Void, Never>?

    init(store: AppStore, library: CorpusLibrary, onCommit: @escaping (CorpusLibrary) -> Void) {
        self.store = store
        self.library = library
        self.onCommit = onCommit
        _rules = State(initialValue: library.rules)
    }

    var body: some View {
        NavigationStack {
            formContent
                .navigationTitle("AI 提取语料")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
                .onDisappear {
                    extractTask?.cancel()
                    extractTask = nil
                }
        }
    }

    private var formContent: some View {
        Form {
            Section("提取规则（可选）") {
                TextField("例如：只收动作描写与环境烘托句", text: $rules, axis: .vertical)
                    .lineLimit(2...5)
            }
            Section("待提取文本") {
                TextEditor(text: $sourceText)
                    .frame(minHeight: 160)
            }
            if let errorText {
                Section {
                    Text(errorText)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("关闭") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(isRunning ? "提取中…" : "开始提取", action: startExtract)
                .disabled(isRunning || sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func startExtract() {
        extractTask?.cancel()
        extractTask = Task { @MainActor in
            defer { extractTask = nil }
            await runExtract()
        }
    }

    @MainActor
    private func runExtract() async {
        errorText = nil
        isRunning = true
        defer { isRunning = false }

        let trimmed = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        do {
            let client = try store.clientForActiveProvider()
            guard let provider = store.settings.activeProvider else {
                errorText = "还没有可用的 AI 服务商"
                return
            }
            let trimmedRules = rules.trimmingCharacters(in: .whitespacesAndNewlines)
            let existingCategories = Array(Set(library.entries.map(\.category).filter { !$0.isEmpty })).sorted()
            let request = WorldRequestContext.request(
                provider: provider,
                messages: PromptComposer.corpusMessages(
                    rules: trimmedRules,
                    fragments: [trimmed],
                    categories: existingCategories
                ),
                failOnLength: true
            )
            let raw = try await client.complete(request)
            // 从 store 取回最新语料库副本合并，避免覆盖提取等待期间的用户编辑。
            let latestLibrary = store.settings.corpusLibraries.first(where: { $0.id == library.id }) ?? library
            let (updated, addedCount) = mergeExtractedEntries(
                from: raw,
                into: latestLibrary,
                rules: trimmedRules
            )
            onCommit(updated)
            store.feedback.showToast(addedCount > 0 ? "已提取 \(addedCount) 条语料" : "没有新增有效语料")
            dismiss()
        } catch {
            if !error.isLLMCancellation {
                errorText = error.localizedDescription
            }
        }
    }

    private func mergeExtractedEntries(
        from raw: String,
        into library: CorpusLibrary,
        rules: String
    ) -> (CorpusLibrary, Int) {
        let parsed = Self.parseEntries(from: raw)
        var updated = library
        updated.rules = rules
        var existingTexts = Set(updated.entries.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let deleted = Set(updated.deletedTextKeys)
        var addedCount = 0
        for item in parsed {
            let textKey = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !textKey.isEmpty,
                  !existingTexts.contains(textKey),
                  !deleted.contains(ContentHash.of(textKey)) else { continue }
            existingTexts.insert(textKey)
            updated.entries.append(item)
            addedCount += 1
        }
        return (updated, addedCount)
    }

    static func parseEntries(from raw: String) -> [CorpusEntry] {
        CorpusExtractParser.parseEntries(from: raw)
    }
}
