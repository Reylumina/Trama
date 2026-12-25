import Foundation
import UIKit

/// 双端共用的流式输出、缓冲节流、后台保活与收尾状态机。
@MainActor
extension WriterController {

    /// 单轮流式请求返回的结构化结果。
    struct WriterStreamRoundOutcome {
        let toolCalls: [LLMToolCall]
        let text: String
        let reasoning: String
        let finishReason: String?
    }

    /// 流式思考预览窗口上限：仅向实时视图暴露末尾 2,400 字（完整思维链保留在 `reasoningBuffer` 落盘），
    /// 控制长 CoT 场景下 `UITextView` 与外层 `VStack` 的重排开销。
    private static let streamingReasoningPreviewLimit = 2_400

    // MARK: - 缓冲与生命周期

    /// 统一重置流式缓冲、预览状态与节流任务。
    func resetStreamingBuffers(clearDisplayTick: Bool) {
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        pendingDelta = ""
        displayBuffer = ""
        displayCharacterCount = 0
        streamingText = ""
        streamingCharacterCount = 0
        reasoningBuffer = ""
        reasoningBufferCharacterCount = 0
        streamingReasoning = clearDisplayTick ? nil : ""
        streamingReasoningCharacterCount = 0
        lastReasoningSyncTime = nil
        if clearDisplayTick {
            displayTick = 0
        }
    }

    /// 初始化一轮生成的会话状态、流式缓冲与后台任务。
    func prepareForGeneration(session: ProjectSession, messageID: String) {
        isGenerating = true
        activeStreamingSession = session
        streamingMessageID = messageID
        resetStreamingBuffers(clearDisplayTick: true)
        stopRequested = false
        backgroundExpired = false
        beginBackgroundTask()
        session.beginGeneration(messageID: messageID)
        // 先落一次盘，保证进程在首个 3 秒窗口内被杀也能看到“生成中”。
        session.saveNow()
    }

    /// 工具调用轮次结束后清空本轮缓冲并重置气泡内容，准备承接下一轮输出。
    func resetRoundStreamingBuffers(session: ProjectSession, messageID: String) {
        resetStreamingBuffers(clearDisplayTick: false)
        displayTick &+= 1
        session.resetStreamingContent(of: messageID)
    }

    // MARK: - 请求执行

    func streamSingleRound(
        _ request: LLMRequest,
        round: Int,
        client: any LLMClient,
        session: ProjectSession,
        messageID: String
    ) async throws -> WriterStreamRoundOutcome? {
        var toolCalls: [LLMToolCall] = []
        var roundText = ""
        var roundReasoning = ""
        var finishReason: String?
        let initialRoundChars = streamingCharacterCount

        do {
            for try await event in client.stream(request) {
                switch event {
                case .delta(let text):
                    if activeToolStatus != nil { activeToolStatus = nil }
                    roundText += text
                    handleStreamEvent(.delta(text), session: session, messageID: messageID)
                case .reasoning(let text):
                    if activeToolStatus != nil { activeToolStatus = nil }
                    roundReasoning += text
                    handleStreamEvent(.reasoning(text), session: session, messageID: messageID)
                case .toolCalls(let calls):
                    toolCalls.append(contentsOf: calls)
                case .finished(let reason):
                    finishReason = reason
                }
                if Task.isCancelled { break }
            }
            return WriterStreamRoundOutcome(
                toolCalls: toolCalls,
                text: roundText,
                reasoning: roundReasoning,
                finishReason: finishReason
            )
        } catch {
            guard shouldFallbackToNonStreaming(
                error: error,
                round: round,
                initialChars: initialRoundChars,
                toolCallsEmpty: toolCalls.isEmpty,
                attemptId: request.attemptId
            ), let attemptId = request.attemptId else {
                throw error
            }
            var compat = request
            compat.attemptId = attemptId + "-compat"
            try await runNonStreamingCompletion(
                compat,
                client: client,
                session: session,
                messageID: messageID
            )
            return nil
        }
    }

    private func shouldFallbackToNonStreaming(
        error: Error,
        round: Int,
        initialChars: Int,
        toolCallsEmpty: Bool,
        attemptId: String?
    ) -> Bool {
        guard round == 0,
              streamingCharacterCount == initialChars,
              pendingDelta.isEmpty,
              displayBuffer.isEmpty,
              toolCallsEmpty,
              !error.isLLMCancellation,
              !Task.isCancelled,
              let attemptId,
              !attemptId.isEmpty,
              let llm = error as? LLMError else {
            return false
        }
        switch llm {
        case .emptyResponse, .decoding:
            return true
        default:
            return false
        }
    }

    /// 非流式请求与流式协议兼容回退共用路径。
    func runNonStreamingCompletion(
        _ request: LLMRequest,
        client: any LLMClient,
        session: ProjectSession,
        messageID: String
    ) async throws {
        var directRequest = request
        directRequest.stream = false
        directRequest.tools = nil
        directRequest.toolChoiceName = nil
        directRequest.parallelToolCalls = nil
        let text = try await client.complete(directRequest)
        guard !text.isEmpty else { return }
        streamingText = text
        streamingCharacterCount = text.count
        pendingDelta += text
        flushStreaming(session: session, messageID: messageID)
    }

    // MARK: - 增量刷新与落盘

    func handleStreamEvent(
        _ event: LLMStreamEvent,
        session: ProjectSession,
        messageID: String
    ) {
        switch event {
        case .delta(let text):
            // 增量写入缓冲后按固定节流周期刷新，避免整段突冲。
            pendingDelta += text
            displayBuffer += text
            displayCharacterCount += text.count
            scheduleStreamingFlush(session: session, messageID: messageID)
            scheduleStreamingDisplay()
        case .reasoning(let text):
            reasoningBuffer += text
            reasoningBufferCharacterCount += text.count
            scheduleStreamingDisplay()
        case .toolCalls:
            break
        case .finished(let reason):
            if let reason, reason.lowercased() == "length" || reason == "max_tokens" {
                session.markInterrupted(messageID)
            }
        }
    }

    /// 安排一次批量落盘，按 `flushInterval` 节流。
    func scheduleStreamingFlush(session: ProjectSession, messageID: String) {
        guard flushTask == nil else { return }
        let interval = flushInterval
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.flushStreaming(session: session, messageID: messageID)
            self.flushTask = nil
        }
    }

    /// 安排一次气泡刷新，按设备状态合并到 `displayInterval`。
    func scheduleStreamingDisplay() {
        guard displayTask == nil else { return }
        let interval = displayInterval
        displayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.displayTask = nil
            self.syncStreamingDisplay()
        }
    }

    /// 文本与思考过程共用一次显示刷新，采用 O(1) 计数比较。
    func syncStreamingDisplay() {
        let textChanged = streamingCharacterCount != displayCharacterCount
        let reasoningChanged =
            streamingReasoningCharacterCount != reasoningBufferCharacterCount
        guard textChanged || reasoningChanged else { return }
        if reasoningChanged {
            streamingReasoningCharacterCount = reasoningBufferCharacterCount
            let now = ContinuousClock.now
            let shouldSyncText = lastReasoningSyncTime.map { now - $0 >= .milliseconds(300) } ?? true
            if shouldSyncText {
                if reasoningBufferCharacterCount > Self.streamingReasoningPreviewLimit {
                    streamingReasoning = "…\n" + String(reasoningBuffer.suffix(Self.streamingReasoningPreviewLimit))
                } else {
                    streamingReasoning = reasoningBuffer
                }
                lastReasoningSyncTime = now
            }
        }
        if textChanged {
            streamingText = displayBuffer
            streamingCharacterCount = displayCharacterCount
        }
        displayTick &+= 1
    }

    /// 把缓冲里的增量并回 session 并安排检查点，避免绕过预览窗造成掉帧。
    func flushStreaming(session: ProjectSession, messageID: String) {
        if reasoningBufferCharacterCount != streamingReasoningCharacterCount {
            syncStreamingDisplay()
        }
        checkpoint(session: session)
    }

    /// 把已收到的增量并回会话并安排检查点（定时落盘及切 Tab / 退后台时调用）。
    func checkpoint(session: ProjectSession) {
        guard isGenerating, let messageID = streamingMessageID else { return }
        persistPendingDelta(session: session, messageID: messageID)
        session.scheduleGenerationCheckpoint()
    }

    func persistPendingDelta(session: ProjectSession, messageID: String) {
        guard !pendingDelta.isEmpty else { return }
        session.appendDelta(pendingDelta, to: messageID)
        pendingDelta = ""
    }

    // MARK: - 后台执行

    /// 进入后台后向系统申请额外执行时间；生成结束或过期时归还。
    func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Generate"
        ) { [weak self] in
            // UIKit 在主线程同步调用过期回调，返回前必须同步归还 backgroundTask。
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isGenerating {
                    self.backgroundExpired = true
                    if let activeSession = self.activeStreamingSession,
                       let messageID = self.streamingMessageID {
                        self.persistPendingDelta(session: activeSession, messageID: messageID)
                        activeSession.markInterrupted(messageID)
                        activeSession.saveNow()
                    }
                    self.stop()
                }
                self.endBackgroundTask()
            }
        }
    }

    func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - 收尾

    func finish(
        failure: Error?,
        session: ProjectSession,
        store: AppStore,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?,
        model: String
    ) {
        defer {
            endBackgroundTask()
            if backgroundExpired,
               session.payload.messages.contains(where: { $0.id == messageID }) {
                session.markInterrupted(messageID)
            }
        }
        // 完成阶段先将末尾缓冲区文本刷新落盘，再进行非空校验。
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        if !displayBuffer.isEmpty {
            streamingText = displayBuffer
            streamingCharacterCount = displayCharacterCount
        }
        if reasoningBufferCharacterCount != streamingReasoningCharacterCount {
            streamingReasoning = reasoningBuffer
            streamingReasoningCharacterCount = reasoningBufferCharacterCount
        }
        if session.payload.messages.contains(where: { $0.id == messageID }) {
            persistPendingDelta(session: session, messageID: messageID)
            flushStreaming(session: session, messageID: messageID)
        }
        session.finishGeneration()

        let completedReasoning = reasoningBuffer.isEmpty ? nil : reasoningBuffer
        let wasStopped = stopRequested
        activeToolStatus = nil
        isGenerating = false
        streamingMessageID = nil
        resetStreamingBuffers(clearDisplayTick: true)
        stopRequested = false
        task = nil

        let produced = session.payload.messages.first(where: { $0.id == messageID })?.content ?? ""
        let cancelled = wasStopped || isCancellation(failure)

        if cancelled {
            if !produced.isEmpty {
                session.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
                store.toast = "生成已停止，已收到的部分内容保存在原气泡"
            } else {
                rollbackEmptyMessage(
                    session: session,
                    messageID: messageID,
                    isNewMessage: isNewMessage,
                    fallbackVariant: fallbackVariant
                )
                store.toast = "生成已停止"
            }
            return
        }

        if let failure {
            rollbackEmptyMessage(
                session: session,
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant
            )
            store.errorMessage = failure.localizedDescription
            return
        }

        // 仅含思考过程而无正文生成时按失败处理。
        guard !produced.isEmpty else {
            rollbackEmptyMessage(
                session: session,
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant
            )
            store.errorMessage = "模型没有返回正文内容，请检查模型是否支持流式输出。"
            return
        }

        session.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
        #if DEBUG
        if LaunchArguments.mockStream {
            print("[MOCK STREAM DONE] chars=\(produced.count)")
        }
        #endif
    }

    private func rollbackEmptyMessage(
        session: ProjectSession,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?
    ) {
        if isNewMessage {
            session.deleteMessage(messageID)
        } else if fallbackVariant != nil {
            session.deleteSelectedVariant(for: messageID)
        }
    }

    private func isCancellation(_ error: Error?) -> Bool {
        guard let error else { return false }
        return error.isLLMCancellation
    }
}
