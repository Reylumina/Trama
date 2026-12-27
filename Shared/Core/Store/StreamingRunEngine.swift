import CoreLLMKit
import CoreModelKit
import Foundation
import Observation

/// 单轮流式请求返回的结构化结果。
struct StreamRoundOutcome {
    let toolCalls: [LLMToolCall]
    let text: String
    let reasoning: String
    let reasoningSignature: String?
    let finishReason: String?
}

/// 挂在 `ProjectSession` 上的流式执行引擎。
///
/// 全部缓冲、节流任务与后台租约均为内部私有状态，生命周期归属单书会话而非视图层。
@MainActor
@Observable
final class StreamingRunEngine {
    /// 流式思考预览窗口上限：仅向实时视图暴露末尾 2,400 字，完整思维链保留在 `reasoningBuffer` 落盘。
    private static let reasoningPreviewLimit = 2_400

    // MARK: - 对外只读观察态

    private(set) var isGenerating = false
    private(set) var streamingMessageID: String?
    private(set) var streamingText = ""
    private(set) var streamingCharacterCount = 0
    private(set) var streamingReasoning: String?
    private(set) var displayTick = 0
    private(set) var activeToolStatus: String?
    private(set) var streamingReasoningCharacterCount = 0

    // MARK: - 内部私有缓冲与句柄

    @ObservationIgnored private var lastReasoningSyncTime: ContinuousClock.Instant?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private weak var conversation: ConversationStore?
    @ObservationIgnored private var scheduleCheckpoint: (() -> Void)?
    @ObservationIgnored private var saveNow: (() -> Void)?
    @ObservationIgnored private var saveNowAndWait: (() async -> Void)?
    @ObservationIgnored private var pendingDelta = ""
    @ObservationIgnored private var pendingDisplayDelta = ""
    @ObservationIgnored private var reasoningBuffer = ""
    @ObservationIgnored private var reasoningBufferCharacterCount = 0
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var displayCharacterCount = 0
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundLease: (any BackgroundTaskLease)?
    @ObservationIgnored private var backgroundExpired = false
    @ObservationIgnored private var stopRequested = false
    private let flushInterval: Duration = .seconds(3)

    /// 界面刷新间隔：默认 33ms，低电量或机身过热时自动降频以省电控温。
    private var displayInterval: Duration {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return .milliseconds(100) }
        switch info.thermalState {
        case .serious, .critical:
            return .milliseconds(80)
        case .fair:
            return .milliseconds(50)
        default:
            return .milliseconds(33)
        }
    }

    var isStopRequested: Bool { stopRequested }

    func isStreaming(_ messageID: String) -> Bool {
        isGenerating && streamingMessageID == messageID
    }

    func setActiveToolStatus(_ status: String?) {
        activeToolStatus = status
    }

    func attachTask(_ newTask: Task<Void, Never>) {
        task = newTask
    }

    func stop() {
        guard isGenerating else { return }
        stopRequested = true
        task?.cancel()
    }

    #if DEBUG
    func debugStartPreview(text: String, messageID: String) {
        isGenerating = true
        streamingMessageID = messageID
        streamingText = text
        streamingCharacterCount = text.count
        streamingReasoning = nil
    }
    #endif

    // MARK: - 会话生命周期

    func bind(
        conversation: ConversationStore,
        scheduleCheckpoint: @escaping () -> Void,
        saveNow: @escaping () -> Void,
        saveNowAndWait: @escaping () async -> Void
    ) {
        self.conversation = conversation
        self.scheduleCheckpoint = scheduleCheckpoint
        self.saveNow = saveNow
        self.saveNowAndWait = saveNowAndWait
    }

    func beginGeneration(messageID: String) {
        isGenerating = true
        streamingMessageID = messageID
        resetBuffers(clearDisplayTick: true)
        stopRequested = false
        backgroundExpired = false
        beginBackgroundTask()
        conversation?.beginGeneration(messageID: messageID)
        saveNow?()
    }

    func resetRoundBuffers(messageID: String) {
        resetBuffers(clearDisplayTick: false)
        displayTick &+= 1
        conversation?.resetStreamingContent(of: messageID)
    }

    private func resetBuffers(clearDisplayTick: Bool) {
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        pendingDelta = ""
        pendingDisplayDelta = ""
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

    // MARK: - 流式请求执行

    func streamSingleRound(
        _ request: LLMRequest,
        round: Int,
        client: any LLMClient,
        messageID: String
    ) async throws -> StreamRoundOutcome? {
        var toolCalls: [LLMToolCall] = []
        var roundText = ""
        var roundReasoning = ""
        var roundReasoningSignature = ""
        var finishReason: String?
        let initialRoundChars = streamingCharacterCount

        do {
            for try await event in client.stream(request) {
                switch event {
                case .delta(let text):
                    if activeToolStatus != nil { activeToolStatus = nil }
                    roundText += text
                    handleStreamEvent(.delta(text), messageID: messageID)
                case .reasoning(let text):
                    if activeToolStatus != nil { activeToolStatus = nil }
                    roundReasoning += text
                    handleStreamEvent(.reasoning(text), messageID: messageID)
                case .reasoningSignature(let signature):
                    roundReasoningSignature += signature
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
                reasoningSignature: roundReasoningSignature.isEmpty ? nil : roundReasoningSignature,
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
            var fallbackRequest = request
            fallbackRequest.attemptId = attemptId + "-nonstream"
            try await runNonStreamingCompletion(
                fallbackRequest,
                client: client,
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
              pendingDisplayDelta.isEmpty,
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

    func runNonStreamingCompletion(
        _ request: LLMRequest,
        client: any LLMClient,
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
        pendingDisplayDelta = ""
        displayCharacterCount = text.count
        pendingDelta += text
        flush(messageID: messageID)
    }

    // MARK: - 增量刷新与检查点

    func handleStreamEvent(
        _ event: LLMStreamEvent,
        messageID: String
    ) {
        switch event {
        case .delta(let text):
            pendingDelta += text
            pendingDisplayDelta += text
            displayCharacterCount += text.count
            scheduleFlush(messageID: messageID)
            scheduleDisplay()
        case .reasoning(let text):
            reasoningBuffer += text
            reasoningBufferCharacterCount += text.count
            scheduleDisplay()
        case .reasoningSignature, .toolCalls:
            break
        case .finished(let reason):
            if let reason, reason.lowercased() == "length" || reason == "max_tokens" {
                conversation?.markInterrupted(messageID)
            }
        }
    }

    private func scheduleFlush(messageID: String) {
        guard flushTask == nil else { return }
        let interval = flushInterval
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.flush(messageID: messageID)
            self.flushTask = nil
        }
    }

    private func scheduleDisplay() {
        guard displayTask == nil else { return }
        let interval = displayInterval
        displayTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: interval)
            guard let self, !Task.isCancelled else { return }
            self.displayTask = nil
            self.syncDisplay()
        }
    }

    private func syncDisplay() {
        let textChanged = streamingCharacterCount != displayCharacterCount
        let reasoningChanged = streamingReasoningCharacterCount != reasoningBufferCharacterCount
        guard textChanged || reasoningChanged else { return }
        if reasoningChanged {
            streamingReasoningCharacterCount = reasoningBufferCharacterCount
            let now = ContinuousClock.now
            let shouldSyncText = lastReasoningSyncTime.map { now - $0 >= .milliseconds(300) } ?? true
            if shouldSyncText {
                if reasoningBufferCharacterCount > Self.reasoningPreviewLimit {
                    streamingReasoning = "…\n" + String(reasoningBuffer.suffix(Self.reasoningPreviewLimit))
                } else {
                    streamingReasoning = reasoningBuffer
                }
                lastReasoningSyncTime = now
            }
        }
        if textChanged {
            if !pendingDisplayDelta.isEmpty {
                streamingText += pendingDisplayDelta
                pendingDisplayDelta.removeAll(keepingCapacity: true)
            }
            streamingCharacterCount = displayCharacterCount
        }
        displayTick &+= 1
    }

    private func flush(messageID: String) {
        if reasoningBufferCharacterCount != streamingReasoningCharacterCount {
            syncDisplay()
        }
        guard isGenerating else { return }
        persistPendingDelta(messageID: messageID)
        scheduleCheckpoint?()
    }

    func checkpoint() {
        guard isGenerating, let messageID = streamingMessageID else { return }
        persistPendingDelta(messageID: messageID)
        scheduleCheckpoint?()
    }

    private func persistPendingDelta(messageID: String) {
        guard !pendingDelta.isEmpty else { return }
        conversation?.appendDelta(pendingDelta, to: messageID)
        pendingDelta = ""
    }

    // MARK: - 后台租约

    private func beginBackgroundTask() {
        guard backgroundLease == nil else { return }
        backgroundLease = BackgroundExecution.begin("Generate") { [weak self] finish in
            guard let self else {
                finish()
                return
            }
            self.backgroundLease = nil
            var waiter: (() async -> Void)?
            if self.isGenerating {
                self.backgroundExpired = true
                if let messageID = self.streamingMessageID {
                    self.persistPendingDelta(messageID: messageID)
                    self.conversation?.markInterrupted(messageID)
                    waiter = self.saveNowAndWait
                }
                self.stop()
            }
            if let waiter {
                Task { @MainActor in
                    defer { finish() }
                    await waiter()
                }
            } else {
                finish()
            }
        }
    }

    private func endBackgroundTask() {
        backgroundLease?.end()
        backgroundLease = nil
    }

    // MARK: - 收尾

    /// 收尾流式生成，返回最终落盘的正文（若成功）。
    @discardableResult
    func finish(
        failure: Error?,
        feedback: FeedbackCenter,
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?,
        model: String
    ) -> String? {
        defer {
            endBackgroundTask()
            if backgroundExpired,
               conversation?.messages.contains(where: { $0.id == messageID }) == true {
                conversation?.markInterrupted(messageID)
            }
        }
        flushTask?.cancel()
        flushTask = nil
        displayTask?.cancel()
        displayTask = nil
        if !pendingDisplayDelta.isEmpty {
            streamingText += pendingDisplayDelta
            pendingDisplayDelta.removeAll(keepingCapacity: true)
            streamingCharacterCount = displayCharacterCount
        }
        if reasoningBufferCharacterCount != streamingReasoningCharacterCount {
            streamingReasoning = reasoningBuffer
            streamingReasoningCharacterCount = reasoningBufferCharacterCount
        }
        if conversation?.messages.contains(where: { $0.id == messageID }) == true {
            persistPendingDelta(messageID: messageID)
            flush(messageID: messageID)
        }
        conversation?.finishGeneration()

        let completedReasoning = reasoningBuffer.isEmpty ? nil : reasoningBuffer
        let wasStopped = stopRequested
        activeToolStatus = nil
        isGenerating = false
        streamingMessageID = nil
        resetBuffers(clearDisplayTick: true)
        stopRequested = false
        task = nil

        let produced = conversation?.messages.first(where: { $0.id == messageID })?.content ?? ""
        let cancelled = wasStopped || (failure?.isLLMCancellation ?? false)

        if cancelled {
            if !produced.isEmpty {
                conversation?.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
                feedback.toast = "生成已停止，已收到的部分内容保存在原气泡"
                return produced
            }
            rollbackEmptyMessage(
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant
            )
            feedback.toast = "生成已停止"
            return nil
        }

        if let failure {
            if !produced.isEmpty {
                conversation?.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
                conversation?.markInterrupted(messageID)
                feedback.errorMessage = failure.localizedDescription
                return produced
            }
            rollbackEmptyMessage(
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant
            )
            feedback.errorMessage = failure.localizedDescription
            return nil
        }

        guard !produced.isEmpty else {
            rollbackEmptyMessage(
                messageID: messageID,
                isNewMessage: isNewMessage,
                fallbackVariant: fallbackVariant
            )
            feedback.errorMessage = "模型没有返回正文内容，请检查模型是否支持流式输出。"
            return nil
        }

        conversation?.finishAssistantMessage(messageID, model: model, reasoning: completedReasoning)
        return produced
    }

    private func rollbackEmptyMessage(
        messageID: String,
        isNewMessage: Bool,
        fallbackVariant: Int?
    ) {
        if isNewMessage {
            conversation?.deleteMessage(messageID)
        } else if fallbackVariant != nil {
            conversation?.deleteSelectedVariant(for: messageID)
        }
    }
}
