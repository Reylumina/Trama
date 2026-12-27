import CoreTextKit
import CoreModelKit
import CoreTextKit
import SwiftUI
import CoreTextKit
import CoreLLMKit

/// 单条对话消息的上下文摘要编辑浮层：将敏感或高感官细节压成客观摘要发给模型，原对话完整保留。
struct MessagePruneSummarySheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let session: ProjectSession
    let message: ChatMessage

    @State private var summaryDraft: String
    @State private var isDistilling = false
    @State private var distillTask: Task<Void, Never>?
    @State private var errorMessage: String?

    init(session: ProjectSession, message: ChatMessage) {
        self.session = session
        self.message = message
        let existing = message.prunedSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = existing.isEmpty ? Self.defaultSnippet(from: message.content) : existing
        _summaryDraft = State(initialValue: fallback)
    }

    private var trimmedDraft: String {
        summaryDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasOriginalContent: Bool {
        !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                summaryEditorSection
                if message.contextMode != .normal {
                    restoreSection
                }
            }
            .navigationTitle("折叠为摘要")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .onDisappear {
                distillTask?.cancel()
                distillTask = nil
            }
            .alert("操作失败", isPresented: errorPresented) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var summaryEditorSection: some View {
        Section {
            TextField(
                "用 1 至 2 句客观交代结果，去除感官与情绪渲染",
                text: $summaryDraft,
                axis: .vertical
            )
            .font(Theme.label)
            .lineLimit(3...8)

            if isDistilling {
                AppStatusLine(kind: .progress, text: "正在提炼中性摘要…")
            }

            Button(action: startDistillation) {
                Label("用当前模型提炼中性摘要", systemImage: "wand.and.stars")
            }
            .disabled(isDistilling || !hasOriginalContent || store.settings.activeProvider == nil)
        } header: {
            AppSectionHeader(title: "发给模型的前情摘要")
        } footer: {
            Text("本地聊天记录不变；发给模型时用这段摘要替代原正文与思维链，减少前场干扰。")
                .font(Theme.metadata)
        }
    }

    private var restoreSection: some View {
        Section {
            Button("恢复发送原文") {
                session.conversation.setMessageContextMode(.normal, for: message.id)
                store.feedback.toast = "已恢复发送原文"
                dismiss()
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            SheetCloseButton(title: "取消") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
            SheetConfirmButton(title: "保存", isEnabled: !trimmedDraft.isEmpty && !isDistilling) {
                session.conversation.setMessageContextMode(.summaryOnly, summary: trimmedDraft, for: message.id)
                store.feedback.toast = "已转为仅发摘要"
                dismiss()
            }
        }
    }

    private func startDistillation() {
        guard !isDistilling else { return }
        guard let provider = store.settings.activeProvider else {
            errorMessage = LLMError.notConfigured.localizedDescription
            return
        }
        isDistilling = true
        let source = UTF16Boundary.codePointTail(message.content, limit: 3_000)
        distillTask = Task { @MainActor in
            defer {
                isDistilling = false
                distillTask = nil
            }
            await runDistillation(provider: provider, source: source)
        }
    }

    @MainActor
    private func runDistillation(provider: ProviderSetting, source: String) async {
        do {
            let client = try store.clientForActiveProvider()
            let request = LLMRequest(
                model: provider.resolvedModel,
                messages: [
                    .system("将下列小说片段或对话轮次压缩为 1 至 2 句中性客观的事实摘要（80 字以内）。只写已发生的事件、时间节点、位置变化或状态结果，剥离感官修辞与情绪渲染；只输出摘要文本。"),
                    .user(source),
                ],
                stream: false,
                temperature: 0.2,
                maxTokens: 256,
                thinkingIntent: .disabled,
                failOnLength: false
            )
            let raw = try await client.complete(request)
            guard !Task.isCancelled else { return }
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                summaryDraft = clean
            }
        } catch {
            guard !Task.isCancelled, !error.isLLMCancellation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private static func defaultSnippet(from content: String) -> String {
        let singleLine = content
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        return singleLine.count <= 60 ? singleLine : String(singleLine.prefix(60)) + "…"
    }
}
