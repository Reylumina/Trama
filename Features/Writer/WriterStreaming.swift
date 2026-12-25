import Foundation
import UIKit

extension WriterController {

    // MARK: - 流式

    func run(
        client: any LLMClient,
        provider: ProviderSetting,
        plan: PromptBudget,
        prepared: WriterPreparedPrompt,
        session: ProjectSession,
        store: AppStore,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?
    ) {
        let messages = prepared.messages
        isGenerating = true
        activeStreamingSession = session
        streamingMessageID = messageID
        streamingText = ""
        streamingCharacterCount = 0
        streamingReasoning = nil
        streamingReasoningCharacterCount = 0
        lastReasoningSyncTime = nil
        displayTick = 0
        pendingDelta = ""
        reasoningBuffer = ""
        reasoningBufferCharacterCount = 0
        displayBuffer = ""
        displayCharacterCount = 0
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        stopRequested = false
        backgroundExpired = false
        beginBackgroundTask()
        session.beginGeneration(messageID: messageID)
        // 先落一次盘，保证进程在首个 3 秒窗口内被杀也能看到“生成中”。
        session.saveNow()

        let useStreaming = store.settings.streamByDefault && provider.stream
        let request = LLMRequest(
            model: provider.resolvedModel,
            messages: messages,
            stream: useStreaming,
            temperature: provider.temperature,
            maxTokens: plan.outputBudget,
            // 思考档位由供应方设置统一决定。
            attemptId: UUID().uuidString,
            tools: prepared.tools.isEmpty ? nil : prepared.tools,
            ephemeralTailInstruction: prepared.ephemeralTailInstruction,
            promptCacheKey: prepared.promptCacheKey,
            extendedCacheTTL: true
        )
        let model = provider.resolvedModel

        // 记录这次实际发出去的提示词，供「提示词回看」。
        session.recordRequestSnapshot(
            model: model,
            messages: messages,
            sourceIds: prepared.sourceIds,
            omittedHistoryMessages: prepared.omittedHistoryMessages,
            maxTokens: request.maxTokens,
            inputBudgetTokens: plan.effectiveInputBudget,
            contextWindow: plan.contextWindow
                ?? TokenEstimator.contextWindow(for: model),
            estimatedInputTokens: prepared.estimatedInputTokens
        )

        let toolHistory = prepared.toolHistory
        task = Task { @MainActor in
            await runGeneration(
                request: request,
                client: client,
                useStreaming: useStreaming,
                toolHistory: toolHistory,
                session: session,
                store: store,
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant,
                model: model
            )
        }
    }

    private struct StreamRoundOutcome {
        let toolCalls: [LLMToolCall]
        let text: String
        let reasoning: String
        let finishReason: String?
    }

    @MainActor
    private func runGeneration(
        request: LLMRequest,
        client: any LLMClient,
        useStreaming: Bool,
        toolHistory: [LLMMessage],
        session: ProjectSession,
        store: AppStore,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?,
        model: String
    ) async {
        var failure: Error?
        do {
            if useStreaming {
                var currentRequest = request
                var round = 0
                while round <= NarrativeReadTools.maxStepsPerTurn {
                    if round == NarrativeReadTools.maxStepsPerTurn {
                        currentRequest.tools = nil
                        currentRequest.toolChoiceName = nil
                    }
                    guard let outcome = try await streamSingleRound(
                        currentRequest,
                        round: round,
                        client: client,
                        session: session,
                        messageID: messageID
                    ) else {
                        activeToolStatus = nil
                        break
                    }
                    guard !Task.isCancelled, !stopRequested else {
                        activeToolStatus = nil
                        break
                    }
                    guard !outcome.toolCalls.isEmpty,
                          round < NarrativeReadTools.maxStepsPerTurn else {
                        if let finishReason = outcome.finishReason {
                            handleStreamEvent(.finished(reason: finishReason), session: session, messageID: messageID)
                        }
                        activeToolStatus = nil
                        break
                    }

                    if !outcome.text.isEmpty {
                        resetRoundStreamingBuffers(session: session, messageID: messageID)
                    }
                    activeToolStatus = toolStatusDescription(for: outcome.toolCalls)
                    let executions = await executeReadToolsInBackground(
                        outcome.toolCalls,
                        toolHistory: toolHistory,
                        session: session,
                        store: store
                    )
                    guard !Task.isCancelled, !stopRequested else {
                        activeToolStatus = nil
                        break
                    }

                    currentRequest.messages.append(
                        .assistantToolCalls(
                            outcome.toolCalls,
                            content: outcome.text,
                            reasoningContent: outcome.reasoning.isEmpty ? nil : outcome.reasoning
                        )
                    )
                    for exec in executions {
                        currentRequest.messages.append(
                            .toolResult(callID: exec.callID, content: exec.output)
                        )
                    }
                    currentRequest.attemptId = UUID().uuidString
                    round += 1
                }
            } else {
                // 用户关闭流式或服务商不支持流式：一次性拿完整段再落盘。
                var directRequest = request
                directRequest.tools = nil
                let text = try await client.complete(directRequest)
                if !text.isEmpty {
                    streamingText = text
                    streamingCharacterCount = text.count
                    pendingDelta += text
                    flushStreaming(session: session, messageID: messageID)
                }
            }
        } catch {
            failure = error
        }
        finish(
            failure: failure,
            session: session,
            store: store,
            messageID: messageID,
            isNewMessage: isNewMessage,
            fallbackVariant: fallbackVariant,
            model: model
        )
    }

    @MainActor
    private func streamSingleRound(
        _ request: LLMRequest,
        round: Int,
        client: any LLMClient,
        session: ProjectSession,
        messageID: String
    ) async throws -> StreamRoundOutcome? {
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
            return StreamRoundOutcome(
                toolCalls: toolCalls,
                text: roundText,
                reasoning: roundReasoning,
                finishReason: finishReason
            )
        } catch {
            let noContentYet = streamingCharacterCount == initialRoundChars
                && pendingDelta.isEmpty
                && displayBuffer.isEmpty
                && toolCalls.isEmpty
                && round == 0
            let isStreamProtocolError: Bool
            if let llm = error as? LLMError {
                switch llm {
                case .emptyResponse, .decoding:
                    isStreamProtocolError = true
                default:
                    isStreamProtocolError = false
                }
            } else {
                isStreamProtocolError = false
            }
            guard noContentYet,
                  isStreamProtocolError,
                  !error.isLLMCancellation,
                  !Task.isCancelled,
                  let attemptId = request.attemptId,
                  !attemptId.isEmpty else {
                throw error
            }
            var compat = request
            compat.stream = false
            compat.tools = nil
            compat.toolChoiceName = nil
            compat.parallelToolCalls = nil
            compat.attemptId = attemptId + "-compat"
            let text = try await client.complete(compat)
            if !text.isEmpty {
                streamingText = text
                streamingCharacterCount = text.count
                pendingDelta += text
                flushStreaming(session: session, messageID: messageID)
            }
            return nil
        }
    }

    private func resetRoundStreamingBuffers(session: ProjectSession, messageID: String) {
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
        streamingReasoning = ""
        streamingReasoningCharacterCount = 0
        displayTick &+= 1
        session.resetStreamingContent(of: messageID)
    }

    private func toolStatusDescription(for calls: [LLMToolCall]) -> String {
        guard let first = calls.first else { return "正在查阅设定…" }
        switch first.functionName {
        case NarrativeReadTools.grepManuscriptName:
            return "正在回查前文…"
        case NarrativeReadTools.readEntityPageName:
            return "正在查阅设定档案…"
        case NarrativeReadTools.restoreTurnName:
            return "正在回看前文对话…"
        default:
            return "正在检索前文…"
        }
    }

    private func executeReadToolsInBackground(
        _ calls: [LLMToolCall],
        toolHistory: [LLMMessage],
        session: ProjectSession,
        store: AppStore
    ) async -> [NarrativeToolExecution] {
        let needsBodyPages = calls.contains { $0.functionName == NarrativeReadTools.grepManuscriptName }
        let materializedState = session.ensureNarrativeState().currentState()
        let causalLimit = session.payload.continuationAnchor
        let losslessHistory = calls.contains { $0.functionName == NarrativeReadTools.restoreTurnName }
            ? toolHistory
            : []

        let canReadByPage = session.canReadByPage
        let pageCount = session.bodyPageCount
        let fileStore = store.fileStore
        let projectID = session.project.id
        let fallbackManuscript = (!needsBodyPages || (canReadByPage && pageCount > 0)) ? nil : session.manuscript
        let cachedBM25 = needsBodyPages ? session.cachedBM25Index() : nil

        let toolTask = Task.detached(priority: .userInitiated) {
            let pages: [String] = needsBodyPages
                ? ProjectSession.loadManuscriptPages(
                    projectID: projectID,
                    canReadByPage: canReadByPage,
                    bodyPageCount: pageCount,
                    fileStore: fileStore,
                    fallbackManuscript: fallbackManuscript
                )
                : []
            let context = NarrativeToolContext(
                pages: pages,
                causalLimit: causalLimit,
                materializedState: materializedState,
                losslessHistory: losslessHistory,
                bm25Index: cachedBM25
            )
            return calls.map { call in
                if Task.isCancelled {
                    return NarrativeToolExecution(callID: call.id, toolName: call.functionName, output: "")
                }
                return NarrativeReadTools.execute(call: call, context: context)
            }
        }
        return await withTaskCancellationHandler {
            await toolTask.value
        } onCancel: {
            toolTask.cancel()
        }
    }

    @MainActor
    private func handleStreamEvent(
        _ event: LLMStreamEvent,
        session: ProjectSession,
        messageID: String
    ) {
        switch event {
        case .delta(let text):
            // 增量文本写入缓冲区后统一走固定帧率节流刷新，避免“平时积压、遇换行整段突冲”的非自然流式跳动。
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

    /// 安排一次批量落盘。已有任务在等就不重复排，按 `flushInterval` 节流。
    private func scheduleStreamingFlush(session: ProjectSession, messageID: String) {
        guard flushTask == nil else { return }
        let interval = flushInterval
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.flushStreaming(session: session, messageID: messageID)
            self.flushTask = nil
        }
    }

    /// 安排一次气泡刷新。按设备状态合并到 `displayInterval` 一次。
    ///
    /// 思考过程文本复用同一次显示刷新，但自身按 300ms 节流同步。
    private func scheduleStreamingDisplay() {
        guard displayTask == nil else { return }
        let interval = displayInterval
        displayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.displayTask = nil
            self.syncStreamingDisplay()
        }
    }

    /// 流式思考预览窗口上限：仅向实时视图暴露末尾 2,400 字（完整思维链保留在 `reasoningBuffer` 落盘），
    /// 控制长 CoT 场景下 `UITextView` 与外层 `VStack` 的重排开销。
    private static let streamingReasoningPreviewLimit = 2_400

    /// 文本与思考过程共用一次显示刷新，全部采用 O(1) 计数比较。
    private func syncStreamingDisplay() {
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

    /// 把缓冲里的增量并回 session 并安排一次生成检查点（按 `flushInterval` 降频）。
    /// 不在此处直接把未截断的 `reasoningBuffer` 赋给 `streamingReasoning`，避免长 CoT 每 3 秒绕过预览窗造成掉帧。
    private func flushStreaming(session: ProjectSession, messageID: String) {
        if reasoningBufferCharacterCount != streamingReasoningCharacterCount {
            syncStreamingDisplay()
        }
        // 定时检查点（约 3 秒间隔）将增量内容持久化至会话存储。
        checkpoint(session: session)
    }

    /// 把已收到的增量并回会话并安排一次检查点（定时落盘及切 Tab / 退后台时调用）。
    func checkpoint(session: ProjectSession) {
        guard isGenerating, let messageID = streamingMessageID else { return }
        persistPendingDelta(session: session, messageID: messageID)
        // 检查点只重写 payload；正文页没有变化，不必整份重编码。
        session.scheduleGenerationCheckpoint()
    }

    private func persistPendingDelta(session: ProjectSession, messageID: String) {
        guard !pendingDelta.isEmpty else { return }
        session.appendDelta(pendingDelta, to: messageID)
        pendingDelta = ""
    }

    // MARK: - 后台执行

    /// 进入后台后向系统申请约 30 秒的额外执行时间；生成结束或过期时归还。
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Generate"
        ) { [weak self] in
            // UIKit 在主线程同步调用过期回调，回调返回前必须同步归还 backgroundTask。
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isGenerating {
                    // 后台执行即将到期：先同步把内存增量落盘并标中断，再中止连接并归还 backgroundTask。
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

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func finish(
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
        // 将末尾增量文本同步至消息会话；若消息已被删除则忽略以防状态回滚。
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
        streamingReasoning = nil
        streamingReasoningCharacterCount = 0
        lastReasoningSyncTime = nil
        streamingText = ""
        streamingCharacterCount = 0
        pendingDelta = ""
        reasoningBuffer = ""
        reasoningBufferCharacterCount = 0
        displayBuffer = ""
        displayCharacterCount = 0
        stopRequested = false
        task = nil

        let produced = session.payload.messages.first(where: { $0.id == messageID })?.content ?? ""
        let cancelled = wasStopped || isCancellation(failure)

        if cancelled {
            if !produced.isEmpty {
                session.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
                store.toast = "生成已停止，已收到的部分内容保存在原气泡"
            } else {
                if isNewMessage {
                    session.deleteMessage(messageID)
                } else if fallbackVariant != nil {
                    session.deleteSelectedVariant(for: messageID)
                }
                store.toast = "生成已停止"
            }
            return
        }

        if let failure {
            if isNewMessage {
                session.deleteMessage(messageID)
            } else if fallbackVariant != nil {
                session.deleteSelectedVariant(for: messageID)
            }
            store.errorMessage = failure.localizedDescription
            return
        }

        // 若仅包含思考过程而无正文生成，视为无效结果并按失败逻辑处理。
        guard !produced.isEmpty else {
            if isNewMessage {
                session.deleteMessage(messageID)
            } else if fallbackVariant != nil {
                session.deleteSelectedVariant(for: messageID)
            }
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

    private func isCancellation(_ error: Error?) -> Bool {
        guard let error else { return false }
        return error.isLLMCancellation
    }
}
