// 语料收集库的弹窗与 AI 提取面板：负责路由分发及从粘贴文本中提取结构化语料。

import CoreModelKit
import SwiftUI
import CoreNarrativeKit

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
        Task { await runExtract() }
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
            let (updated, addedCount) = mergeExtractedEntries(
                from: raw,
                into: library,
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
        let existingTexts = Set(updated.entries.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) })
        let deleted = Set(updated.deletedTextKeys)
        var addedCount = 0
        for item in parsed {
            let textKey = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !textKey.isEmpty,
                  !existingTexts.contains(textKey),
                  !deleted.contains(ContentHash.of(textKey)) else { continue }
            updated.entries.append(item)
            addedCount += 1
        }
        return (updated, addedCount)
    }

    static func parseEntries(from raw: String) -> [CorpusEntry] {
        guard let json = JSONExtract.extractJSON(from: raw),
              let data = json.data(using: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let items: [ExtractedCorpusItem]
        if let wrapped = try? decoder.decode(ExtractedCorpusResponse.self, from: data),
           let list = wrapped.entries {
            items = list
        } else if let list = try? decoder.decode([ExtractedCorpusItem].self, from: data) {
            items = list
        } else {
            return []
        }
        return items.compactMap { $0.toCorpusEntry() }
    }
}

private struct ExtractedCorpusResponse: Decodable {
    let entries: [ExtractedCorpusItem]?
}

private struct ExtractedCorpusItem: Decodable {
    let title: String?
    let text: String?
    let sentence: String?
    let category: String?
    let tags: [String]?

    func toCorpusEntry() -> CorpusEntry? {
        let resolvedText = (text ?? sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedText.isEmpty else { return nil }
        let resolvedTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCategory = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTags = (tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return CorpusEntry(
            source: "AI提取",
            title: resolvedTitle.isEmpty ? String(resolvedText.prefix(16)) : resolvedTitle,
            text: resolvedText,
            category: resolvedCategory,
            tags: resolvedTags
        )
    }
}
