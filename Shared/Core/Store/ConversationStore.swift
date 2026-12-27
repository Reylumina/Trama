import CoreContextKit
import CoreModelKit
import Foundation
import Observation

/// 单书对话、草稿、生成状态标记与请求快照的组合状态对象。
///
/// 替代分散在 `ProjectPayload` 与双端 `SessionChat.swift` 中的重复对话操作，
/// 隔离高频流式增量与草稿编辑的 `@Observable` 失效范围。
@MainActor
@Observable
final class ConversationStore {
    var messages: [ChatMessage]
    var composerDraft: String
    var generatingMessageID: String?
    var interruptedMessageIDs: [String]
    var requestSnapshots: [RequestSnapshot]
    @ObservationIgnored var snapshotsDirty = false

    @ObservationIgnored var onScheduleSave: () -> Void = {}
    @ObservationIgnored var onInvalidateReFoldBoundary: (Int) -> Void = { _ in }

    /// 提示词回看的总量预算上限（估算 Token）。
    private static let requestSnapshotTokenBudget = 200_000

    init(
        messages: [ChatMessage] = [],
        composerDraft: String = "",
        generatingMessageID: String? = nil,
        interruptedMessageIDs: [String] = [],
        requestSnapshots: [RequestSnapshot] = []
    ) {
        self.messages = messages
        self.composerDraft = composerDraft
        self.generatingMessageID = generatingMessageID
        self.interruptedMessageIDs = interruptedMessageIDs
        self.requestSnapshots = requestSnapshots
    }

    func apply<P: StorableProjectPayload>(to payload: inout P) {
        payload.messages = messages
        payload.composerDraft = composerDraft
        payload.generatingMessageID = generatingMessageID
        payload.interruptedMessageIDs = interruptedMessageIDs.isEmpty ? nil : interruptedMessageIDs
    }

    func reload<P: StorableProjectPayload>(from payload: P, requestSnapshots: [RequestSnapshot]) {
        self.messages = payload.messages
        self.composerDraft = payload.composerDraft
        self.generatingMessageID = payload.generatingMessageID
        self.interruptedMessageIDs = payload.interruptedMessageIDs ?? []
        self.requestSnapshots = requestSnapshots
        self.snapshotsDirty = false
    }

    func resetForBookClear() {
        messages = []
        composerDraft = ""
        generatingMessageID = nil
        interruptedMessageIDs = []
        requestSnapshots = []
        snapshotsDirty = true
    }

    // MARK: - 生成状态

    func beginGeneration(messageID: String) {
        generatingMessageID = messageID
        interruptedMessageIDs.removeAll { $0 == messageID }
        onScheduleSave()
    }

    func finishGeneration() {
        guard generatingMessageID != nil else { return }
        generatingMessageID = nil
        onScheduleSave()
    }

    func markInterrupted(_ messageID: String) {
        generatingMessageID = nil
        if !interruptedMessageIDs.contains(messageID) {
            interruptedMessageIDs.append(messageID)
        }
        onScheduleSave()
    }

    func clearInterrupted(_ messageID: String) {
        guard interruptedMessageIDs.contains(messageID) else { return }
        interruptedMessageIDs.removeAll { $0 == messageID }
        onScheduleSave()
    }

    func isInterrupted(_ messageID: String) -> Bool {
        interruptedMessageIDs.contains(messageID)
    }

    // MARK: - 对话操作

    @discardableResult
    func addUserMessage(_ text: String) -> ChatMessage {
        let message = ChatMessage(role: .user, content: text)
        messages.append(message)
        onScheduleSave()
        return message
    }

    @discardableResult
    func beginAssistantMessage(model: String?) -> ChatMessage {
        let message = ChatMessage(role: .assistant, content: "", model: model)
        messages.append(message)
        return message
    }

    func appendDelta(_ text: String, to messageID: String) {
        mutateMessage(messageID, save: false) { message in
            message.content += text
            return true
        }
    }

    func resetStreamingContent(of messageID: String) {
        mutateMessage(messageID, save: false) { message in
            guard !message.content.isEmpty else { return false }
            message.content = ""
            return true
        }
    }

    func finishAssistantMessage(_ messageID: String, model: String?, reasoning: String? = nil) {
        mutateMessage(messageID) { message in
            message.model = model ?? message.model
            if let reasoning, !reasoning.isEmpty {
                message.setReasoning(reasoning, forVariant: message.selectedVariant)
            }
            return true
        }
    }

    func addVariant(to messageID: String) {
        mutateMessage(messageID, save: false) { message in
            message.variants.append("")
            if message.variantReasonings != nil {
                message.variantReasonings?.append("")
            }
            message.selectedVariant = message.variants.count - 1
            return true
        }
    }

    func selectVariant(_ variant: Int, for messageID: String) {
        mutateMessage(messageID) { message in
            guard message.variants.indices.contains(variant) else { return false }
            message.selectedVariant = variant
            return true
        }
    }

    func keepOnlySelectedVariant(for messageID: String) {
        mutateMessage(messageID) { message in
            guard message.variants.count > 1 else { return false }
            let selected = min(max(message.selectedVariant, 0), message.variants.count - 1)
            message.variants = [message.variants[selected]]
            if let reasonings = message.variantReasonings {
                let kept = reasonings.indices.contains(selected) ? reasonings[selected] : ""
                message.variantReasonings = kept.isEmpty ? nil : [kept]
            }
            message.selectedVariant = 0
            return true
        }
    }

    func deleteMessage(_ messageID: String) {
        let removedIndex = messages.firstIndex { $0.id == messageID }
        messages.removeAll { $0.id == messageID }
        if let removedIndex {
            onInvalidateReFoldBoundary(removedIndex)
        }
        onScheduleSave()
    }

    @discardableResult
    func withdraw(from messageID: String) -> [ChatMessage] {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return [] }
        let removed = Array(messages[index...])
        messages.removeSubrange(index...)
        onInvalidateReFoldBoundary(index)
        onScheduleSave()
        return removed
    }

    func restore(_ restored: [ChatMessage], at index: Int?) {
        guard !restored.isEmpty else { return }
        if let index, index >= 0, index <= messages.count {
            messages.insert(contentsOf: restored, at: index)
        } else {
            messages.append(contentsOf: restored)
        }
        onInvalidateReFoldBoundary(index ?? 0)
        onScheduleSave()
    }

    func deleteMessages(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let minIndex = messages.indices.first { ids.contains(messages[$0].id) }
        messages.removeAll { ids.contains($0.id) }
        if let minIndex {
            onInvalidateReFoldBoundary(minIndex)
        }
        onScheduleSave()
    }

    func clearConversation() {
        guard !messages.isEmpty else { return }
        messages.removeAll()
        onInvalidateReFoldBoundary(0)
        onScheduleSave()
    }

    func setMessageContextMode(
        _ mode: MessageContextMode,
        summary: String = "",
        for messageID: String
    ) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages[idx].contextMode = mode
        if mode == .summaryOnly {
            messages[idx].prunedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if mode == .normal {
            messages[idx].prunedSummary = ""
        }
        onInvalidateReFoldBoundary(idx)
        onScheduleSave()
    }

    @discardableResult
    func autoPruneMessagesBefore(messageID: String?, bridgeSummary: String) -> Int {
        guard let messageID,
              let targetIdx = messages.firstIndex(where: { $0.id == messageID }),
              targetIdx > 0
        else {
            return 0
        }
        let normalIndices = (0..<targetIdx).filter { idx in
            let msg = messages[idx]
            return msg.contextMode == .normal
                && !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !normalIndices.isEmpty, let firstIdx = normalIndices.first else { return 0 }

        let cleanBridge = bridgeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastNormalIdx = normalIndices[normalIndices.count - 1]
        for idx in normalIndices {
            if idx == lastNormalIdx && !cleanBridge.isEmpty {
                messages[idx].contextMode = .summaryOnly
                messages[idx].prunedSummary = cleanBridge
            } else {
                messages[idx].contextMode = .excluded
            }
        }
        onInvalidateReFoldBoundary(firstIdx)
        onScheduleSave()
        return normalIndices.count
    }

    func deleteSelectedVariant(for messageID: String) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        var message = messages[index]
        if message.variants.count <= 1 {
            messages.remove(at: index)
            onInvalidateReFoldBoundary(index)
        } else {
            let removed = min(max(message.selectedVariant, 0), message.variants.count - 1)
            message.variants.remove(at: removed)
            if var reasonings = message.variantReasonings, reasonings.indices.contains(removed) {
                reasonings.remove(at: removed)
                message.variantReasonings = reasonings
            }
            if message.selectedVariant >= message.variants.count {
                message.selectedVariant = message.variants.count - 1
            }
            messages[index] = message
        }
        onScheduleSave()
    }

    func rollbackToMessage(_ messageID: String) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        messages.removeSubrange(index..<messages.count)
        onInvalidateReFoldBoundary(index)
        onScheduleSave()
    }

    // MARK: - 请求快照

    func recordRequestSnapshot(
        model: String,
        messages: [LLMMessage],
        sourceIds: [String],
        omittedHistoryMessages: Int,
        maxTokens: Int,
        inputBudgetTokens: Int,
        contextWindow: Int,
        estimatedInputTokens: Int? = nil
    ) {
        let snapshot = RequestSnapshot(
            createdAt: Date(),
            modelId: model,
            sourceIds: sourceIds,
            messages: messages,
            estimatedInputTokens: estimatedInputTokens
                ?? TokenEstimator.estimate(messages: messages),
            inputBudgetTokens: inputBudgetTokens,
            modelContextWindowTokens: contextWindow,
            outputReserveTokens: maxTokens,
            omittedHistoryMessages: omittedHistoryMessages
        )
        requestSnapshots.append(snapshot)
        trimRequestSnapshots()
        snapshotsDirty = true
        onScheduleSave()
    }

    func deleteRequestSnapshots(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        requestSnapshots.removeAll { ids.contains($0.id) }
        snapshotsDirty = true
        onScheduleSave()
    }

    func clearRequestSnapshots() {
        guard !requestSnapshots.isEmpty else { return }
        requestSnapshots.removeAll()
        snapshotsDirty = true
        onScheduleSave()
    }

    private func trimRequestSnapshots() {
        var totalTokens = requestSnapshots.reduce(0) {
            $0 + $1.estimatedInputTokens
        }
        while requestSnapshots.count > 30
            || (totalTokens > Self.requestSnapshotTokenBudget
                && requestSnapshots.count > 1) {
            totalTokens -= requestSnapshots.removeFirst().estimatedInputTokens
        }
    }

    private func mutateMessage(
        _ messageID: String,
        save: Bool = true,
        _ transform: (inout ChatMessage) -> Bool
    ) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        var message = messages[index]
        guard transform(&message) else { return }
        messages[index] = message
        if save { onScheduleSave() }
    }
}
