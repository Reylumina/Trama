import CoreContextKit
import CoreModelKit
import Foundation

extension ProjectSession {

    // MARK: - 生成状态

    func beginGeneration(messageID: String) {
        payload.generatingMessageID = messageID
        payload.interruptedMessageIDs = (payload.interruptedMessageIDs ?? [])
            .filter { $0 != messageID }
        scheduleSave()
    }

    func finishGeneration() {
        guard payload.generatingMessageID != nil else { return }
        payload.generatingMessageID = nil
        scheduleSave()
    }

    func markInterrupted(_ messageID: String) {
        payload.generatingMessageID = nil
        var ids = payload.interruptedMessageIDs ?? []
        if !ids.contains(messageID) { ids.append(messageID) }
        payload.interruptedMessageIDs = ids
        scheduleSave()
    }

    func clearInterrupted(_ messageID: String) {
        guard let ids = payload.interruptedMessageIDs, ids.contains(messageID) else {
            return
        }
        payload.interruptedMessageIDs = ids.filter { $0 != messageID }
        scheduleSave()
    }

    func isInterrupted(_ messageID: String) -> Bool {
        (payload.interruptedMessageIDs ?? []).contains(messageID)
    }


    /// 清理历史版本：仅保留当前展示的版本。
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

    /// 删除单条消息，适用于用户指令与模型生成的回复。
    func deleteMessage(_ messageID: String) {
        let removedIndex = payload.messages.firstIndex { $0.id == messageID }
        payload.messages.removeAll { $0.id == messageID }
        if let removedIndex {
            invalidateReFoldBoundary(fromTurnIndex: removedIndex)
        }
        scheduleSave()
    }

    /// 撤回一条用户指令：删掉它和它之后的所有消息（含它引出的回复）。
    ///
    /// 返回被删除的消息切片，供调用方实现撤销恢复。
    @discardableResult
    func withdraw(from messageID: String) -> [ChatMessage] {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID }) else { return [] }
        let removed = Array(payload.messages[index...])
        payload.messages.removeSubrange(index...)
        invalidateReFoldBoundary(fromTurnIndex: index)
        scheduleSave()
        return removed
    }

    /// 把撤回掉的一段接回原位置。
    ///
    /// 不可直接追加至末尾：若撤回后存在新产生消息，追加至末尾会导致对话时序颠倒，
    /// 破坏上下文顺序。
    func restore(_ messages: [ChatMessage], at index: Int?) {
        guard !messages.isEmpty else { return }
        if let index, index >= 0, index <= payload.messages.count {
            payload.messages.insert(contentsOf: messages, at: index)
        } else {
            payload.messages.append(contentsOf: messages)
        }
        invalidateReFoldBoundary(fromTurnIndex: index ?? 0)
        scheduleSave()
    }

    /// 多选删除：一次移除多条消息，只发一次保存。
    func deleteMessages(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let minIndex = payload.messages.indices.first { ids.contains(payload.messages[$0].id) }
        payload.messages.removeAll { ids.contains($0.id) }
        if let minIndex {
            invalidateReFoldBoundary(fromTurnIndex: minIndex)
        }
        scheduleSave()
    }

    /// 清空码字机全部对话记录。
    func clearConversation() {
        guard !payload.messages.isEmpty else { return }
        payload.messages.removeAll()
        invalidateReFoldBoundary(fromTurnIndex: 0)
        scheduleSave()
    }

    /// 重置本书状态：保留正文与章节，清空档案、剧情、语料、对话记录与定位锚点。
    func resetBookState(now: Date = Date()) {
        guard !isReadOnly else { return }
        narrative.resetForBookClear(now: now)

        payload.messages = []
        payload.composerDraft = ""
        payload.requestSnapshots = []
        payload.continuationAnchor = nil
        payload.sceneBoundaryOffset = nil
        payload.bodyAppendReceipts = []
        payload.lastBodyAppendUndo = nil
        payload.generatingMessageID = nil
        payload.interruptedMessageIDs = nil
        payload.readerOffset = 0
        payload.readerBookmarkOffset = 0
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.position(project.id))
        UserDefaults.standard.removeObject(forKey: ReaderStorageKey.bookmark(project.id))

        try? saveNarrativeStateNow()
        saveNow()
    }

    /// 更新单条对话消息的上下文参与策略（正常发送 / 仅发摘要 / 排除）。
    func setMessageContextMode(
        _ mode: MessageContextMode,
        summary: String = "",
        for messageID: String
    ) {
        guard let idx = payload.messages.firstIndex(where: { $0.id == messageID }) else { return }
        payload.messages[idx].contextMode = mode
        if mode == .summaryOnly {
            payload.messages[idx].prunedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if mode == .normal {
            payload.messages[idx].prunedSummary = ""
        }
        invalidateReFoldBoundary(fromTurnIndex: idx)
        scheduleSave()
    }

    /// 自动换场剪枝：仅收起目标消息之前仍处于 `.normal` 状态的旧场气泡，保留用户手动设置与后续消息。
    @discardableResult
    func autoPruneMessagesBefore(messageID: String?, bridgeSummary: String) -> Int {
        guard let messageID,
              let targetIdx = payload.messages.firstIndex(where: { $0.id == messageID }),
              targetIdx > 0
        else {
            return 0
        }
        let normalIndices = (0..<targetIdx).filter { idx in
            let msg = payload.messages[idx]
            return msg.contextMode == .normal
                && !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !normalIndices.isEmpty, let firstIdx = normalIndices.first else { return 0 }

        let cleanBridge = bridgeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastNormalIdx = normalIndices[normalIndices.count - 1]
        for idx in normalIndices {
            if idx == lastNormalIdx && !cleanBridge.isEmpty {
                payload.messages[idx].contextMode = .summaryOnly
                payload.messages[idx].prunedSummary = cleanBridge
            } else {
                payload.messages[idx].contextMode = .excluded
            }
        }
        invalidateReFoldBoundary(fromTurnIndex: firstIdx)
        scheduleSave()
        return normalIndices.count
    }


    // MARK: - 对话

    @discardableResult
    func addUserMessage(_ text: String) -> ChatMessage {
        let message = ChatMessage(role: .user, content: text)
        payload.messages.append(message)
        scheduleSave()
        return message
    }

    /// 先插入一条空的助手消息，流式增量往它里面写。
    @discardableResult
    func beginAssistantMessage(model: String?) -> ChatMessage {
        let message = ChatMessage(role: .assistant, content: "", model: model)
        payload.messages.append(message)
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

    /// 重新生成：为当前助手消息创建新分支，历史生成内容保留在 variants 中。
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


    private func mutateMessage(
        _ messageID: String,
        save: Bool = true,
        _ transform: (inout ChatMessage) -> Bool
    ) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID }) else { return }
        var message = payload.messages[index]
        guard transform(&message) else { return }
        payload.messages[index] = message
        if save { scheduleSave() }
    }

    /// 删除当前展示的版本。
    ///
    /// 存在多个版本时仅删除当前版本；若仅剩单版本则连同消息气泡一并移除。
    /// （遵循气泡级单版本回退规则，不涉及会话级状态回滚）。
    func deleteSelectedVariant(for messageID: String) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        var message = payload.messages[index]
        if message.variants.count <= 1 {
            payload.messages.remove(at: index)
            invalidateReFoldBoundary(fromTurnIndex: index)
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
            payload.messages[index] = message
        }
        scheduleSave()
    }

    /// 将对话回退到指定消息之前。
    func rollbackToMessage(_ messageID: String) {
        guard let index = payload.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        payload.messages.removeSubrange(index..<payload.messages.count)
        invalidateReFoldBoundary(fromTurnIndex: index)
        scheduleSave()
    }

    /// 记录一次请求快照（「提示词回看」）。
    ///
    /// 仅限制 30 条数量上限可能导致大文本快照占用过多体积，增加后续序列化开销。
    /// 引入 Token 总量预算约束（中文约 3 字节/Token），且至少保留最新一条记录。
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
        payload.requestSnapshots.append(snapshot)
        trimRequestSnapshots()
        scheduleSave()
    }

    /// 提示词回看的总量预算上限（估算 Token），满足最近数次请求的回溯需求。
    private static let requestSnapshotTokenBudget = 200_000

    private func trimRequestSnapshots() {
        var totalTokens = payload.requestSnapshots.reduce(0) {
            $0 + $1.estimatedInputTokens
        }
        while payload.requestSnapshots.count > 30
            || (totalTokens > Self.requestSnapshotTokenBudget
                && payload.requestSnapshots.count > 1) {
            totalTokens -= payload.requestSnapshots.removeFirst().estimatedInputTokens
        }
    }

    /// 删除单条/多条回看记录。只清审计日志，不影响后续请求。
    func deleteRequestSnapshots(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        payload.requestSnapshots.removeAll { ids.contains($0.id) }
        scheduleSave()
    }

    func clearRequestSnapshots() {
        guard !payload.requestSnapshots.isEmpty else { return }
        payload.requestSnapshots.removeAll()
        scheduleSave()
    }
}
