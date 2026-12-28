// 写作台生成状态机：负责请求组装、上下文预算校验、流式调度与取消重试。

import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import Observation

/// 码字机单本书的写作准备与预算编排控制器。
///
/// 流式缓冲、节流任务与后台租约由 `session.streaming: StreamingRunEngine` 承担。
@MainActor
@Observable
final class WriterController {
    typealias SuspendedSend = WriterFlowTypes.SuspendedSend
    typealias BudgetDismissal = WriterFlowTypes.BudgetDismissal
    typealias BudgetAlert = WriterFlowTypes.BudgetAlert
    typealias PendingAction = WriterFlowTypes.PendingAction
    typealias Preparation = WriterFlowTypes.Preparation
    typealias InlineManuscriptResolution = WriterFlowTypes.InlineManuscriptResolution

    let streaming: StreamingRunEngine

    // MARK: - 准备阶段与预算状态

    var isPreparing = false
    var budgetAlert: BudgetAlert?
    var instructionToRestore: String?
    var suspended: SuspendedSend?

    private struct PreparedAssembly {
        let retryResult: WriterPromptRetryResult
        let bm25Index: ManuscriptIndex.IncrementalBM25Index?
    }

    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var prepareGeneration = 0

    init(streaming: StreamingRunEngine) {
        self.streaming = streaming
    }

    // MARK: - 委托至 StreamingRunEngine 的只读状态

    var isGenerating: Bool { streaming.isGenerating }
    var streamingMessageID: String? { streaming.streamingMessageID }
    var streamingText: String { streaming.streamingText }
    var streamingCharacterCount: Int { streaming.streamingCharacterCount }
    var streamingReasoning: String? { streaming.streamingReasoning }
    var streamingReasoningCharacterCount: Int { streaming.streamingReasoningCharacterCount }
    var displayTick: Int { streaming.displayTick }
    var activeToolStatus: String? { streaming.activeToolStatus }
    var isBusy: Bool { streaming.isGenerating || isPreparing }

    func isStreaming(_ messageID: String) -> Bool {
        streaming.isStreaming(messageID)
    }

    func checkpoint(session: ProjectSession) {
        streaming.checkpoint()
    }

    func consumeInstructionToRestore() -> String? {
        defer { instructionToRestore = nil }
        return instructionToRestore
    }

    #if DEBUG
    func debugStartPreview(text: String, messageID: String) {
        streaming.debugStartPreview(text: text, messageID: messageID)
    }
    #endif

    // MARK: - 取消与预算弹窗

    func stop() {
        if isPreparing {
            prepareGeneration &+= 1
            prepareTask?.cancel()
            prepareTask = nil
            isPreparing = false
            return
        }
        streaming.stop()
    }

    func dismissBudget(_ intent: BudgetDismissal, session: ProjectSession) {
        if intent.retractsUserMessage, let suspended {
            if let restored = WriterFlowSupport.retractSend(
                suspended.action,
                userMessageID: suspended.userMessageID,
                session: session
            ) {
                instructionToRestore = restored
            }
            self.suspended = nil
        }
        budgetAlert = nil
    }

    func republishBudgetAlert() {
        guard let suspended else { return }
        budgetAlert = suspended.alert
    }

    private func retractSend(
        _ action: PendingAction,
        userMessageID: String?,
        session: ProjectSession
    ) {
        if let restored = WriterFlowSupport.retractSend(
            action,
            userMessageID: userMessageID,
            session: session
        ) {
            instructionToRestore = restored
        }
    }

    private func abortPreparation(
        _ preparation: Preparation,
        session: ProjectSession,
        store: AppStore,
        message: String
    ) {
        budgetAlert = nil
        suspended = nil
        retractSend(preparation.action, userMessageID: preparation.userMessageID, session: session)
        store.feedback.errorMessage = message
    }

    private func suspendForBudget(
        estimated: Int,
        plan: PromptBudget,
        preparation: Preparation
    ) {
        let alert = BudgetAlert(
            estimated: estimated,
            limit: plan.effectiveInputBudget,
            window: plan.contextWindow ?? 0,
            reserve: plan.outputBudget
        )
        suspended = SuspendedSend(
            action: preparation.action,
            userMessageID: preparation.userMessageID,
            alert: alert
        )
        budgetAlert = alert
    }

    // MARK: - 入口

    @discardableResult
    func send(_ text: String, session: ProjectSession, store: AppStore) -> Bool {
        let instruction = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !isGenerating, !isPreparing else { return false }
        return start(
            action: .send(instruction: instruction),
            session: session,
            store: store,
            bodyRange: .full
        )
    }

    func continueWriting(session: ProjectSession, store: AppStore) {
        guard !isGenerating, !isPreparing else { return }
        _ = start(
            action: .continueWriting,
            session: session,
            store: store,
            bodyRange: .full
        )
    }

    func regenerate(messageID: String, session: ProjectSession, store: AppStore) {
        guard !isGenerating, !isPreparing else { return }
        guard let index = session.conversation.messages.firstIndex(where: { $0.id == messageID }),
              session.conversation.messages[index].role == .assistant else {
            store.feedback.toast = "该助手消息已不存在"
            return
        }
        session.conversation.clearInterrupted(messageID)
        let previousVariant = session.conversation.messages[index].selectedVariant
        _ = start(
            action: .regenerate(beforeIndex: index),
            session: session,
            store: store,
            bodyRange: .full,
            regenerateFallbackVariant: previousVariant
        )
    }

    func retryAfterTrimming(session: ProjectSession, store: AppStore) {
        guard let suspended else {
            budgetAlert = nil
            return
        }
        guard let builderAction = builderAction(for: suspended.action, session: session) else {
            budgetAlert = nil
            self.suspended = nil
            retractSend(suspended.action, userMessageID: suspended.userMessageID, session: session)
            store.feedback.errorMessage = "上下文预算信息已过期，请重新发送。"
            return
        }
        let started = start(
            action: builderAction,
            session: session,
            store: store,
            bodyRange: .full,
            retry: suspended.action,
            preparedUserMessageID: suspended.userMessageID
        )
        budgetAlert = nil
        self.suspended = nil
        if !started {
            retractSend(suspended.action, userMessageID: suspended.userMessageID, session: session)
        }
    }

    // MARK: - 准备与提交

    private func resolveInlineManuscript(for session: ProjectSession) -> InlineManuscriptResolution {
        let canReadByPage = session.canReadByPage
        let bodyPageCount = session.bodyPageCount
        let needsFullInBackground = canReadByPage && bodyPageCount > 0
            && (session.continuationAnchor != nil
                || session.bodyPromptSendWhole
                || (session.sceneBoundaryOffset ?? 0) > 0)
        let inlineManuscript: String
        if needsFullInBackground {
            inlineManuscript = ""
        } else if canReadByPage && bodyPageCount > 0 {
            let tailLimit = max(12_000, session.bodyPromptTailCodePoints * 2)
            inlineManuscript = session.readManuscriptTail(maxUTF16: tailLimit)
        } else {
            inlineManuscript = session.manuscript
        }
        return InlineManuscriptResolution(
            canReadByPage: canReadByPage,
            bodyPageCount: bodyPageCount,
            needsFullInBackground: needsFullInBackground,
            inlineManuscript: inlineManuscript
        )
    }

    private func start(
        action: WriterPromptAction,
        session: ProjectSession,
        store: AppStore,
        bodyRange: PromptBodyRange,
        retry: PendingAction? = nil,
        regenerateFallbackVariant: Int? = nil,
        preparedUserMessageID: String? = nil
    ) -> Bool {
        do {
            let (client, provider) = try WriterFlowSupport.activeClient(store: store)
            let resolution = resolveInlineManuscript(for: session)
            let snapshot = try promptSnapshot(
                action: action,
                session: session,
                store: store,
                manuscript: resolution.inlineManuscript,
                bodyRange: bodyRange,
                provider: provider,
                excludingMessageID: preparedUserMessageID
            )
            var userMessageID = preparedUserMessageID
            if userMessageID == nil, case .send(let instruction) = action {
                userMessageID = session.conversation.addUserMessage(instruction).id
                session.saveNow()
            }
            let preparation = Preparation(
                action: pendingAction(for: snapshot.action, messages: snapshot.messages),
                regenerateFallbackVariant: regenerateFallbackVariant
                    ?? fallbackVariant(for: snapshot.action, session: session),
                userMessageID: userMessageID,
                client: client,
                provider: provider
            )
            let shouldSyncBM25 = snapshot.narrativeState != nil
                && session.manuscriptUTF16Length > max(2_000, snapshot.bodyPromptTailCodePoints)
            launchBackgroundAssembly(
                snapshot: snapshot,
                resolution: resolution,
                cachedBM25: shouldSyncBM25 ? session.narrative.incrementalBM25 : nil,
                domainTerms: shouldSyncBM25 ? session.narrative.domainTerms() : [],
                isRetry: retry != nil,
                preparation: preparation,
                session: session,
                store: store
            )
            return true
        } catch {
            store.feedback.errorMessage = error.localizedDescription
            return false
        }
    }

    private func launchBackgroundAssembly(
        snapshot: WriterPromptSnapshot,
        resolution: InlineManuscriptResolution,
        cachedBM25: ManuscriptIndex.IncrementalBM25Index?,
        domainTerms: Set<String>,
        isRetry: Bool,
        preparation: Preparation,
        session: ProjectSession,
        store: AppStore
    ) {
        let projectID = session.project.id
        let fileStore = store.fileStore
        let fallbackText = resolution.canReadByPage && resolution.bodyPageCount > 0
            ? nil
            : resolution.inlineManuscript

        isPreparing = true
        prepareGeneration &+= 1
        let generation = prepareGeneration
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            let outcome: Result<PreparedAssembly, Error>
            do {
                let assembly = try await Self.prepareAssembly(
                    snapshot: snapshot,
                    resolution: resolution,
                    cachedBM25: cachedBM25,
                    domainTerms: domainTerms,
                    isRetry: isRetry,
                    projectID: projectID,
                    fileStore: fileStore,
                    fallbackText: fallbackText
                )
                outcome = .success(assembly)
            } catch {
                outcome = .failure(error)
            }
            self?.applyAssemblyOutcome(
                outcome,
                generation: generation,
                preparation: preparation,
                session: session,
                store: store
            )
        }
    }

    private nonisolated static func prepareAssembly(
        snapshot: WriterPromptSnapshot,
        resolution: InlineManuscriptResolution,
        cachedBM25: ManuscriptIndex.IncrementalBM25Index?,
        domainTerms: Set<String>,
        isRetry: Bool,
        projectID: String,
        fileStore: FileStore,
        fallbackText: String?
    ) async throws -> PreparedAssembly {
        var localSnapshot = snapshot
        if resolution.needsFullInBackground {
            let pages = ProjectSession.loadManuscriptPages(
                projectID: projectID,
                canReadByPage: resolution.canReadByPage,
                bodyPageCount: resolution.bodyPageCount,
                fileStore: fileStore,
                fallbackManuscript: nil
            )
            localSnapshot.manuscript = pages.joined()
        }
        var updatedBM25: ManuscriptIndex.IncrementalBM25Index?
        if let cachedBM25 {
            let synced = try ProjectSession.syncBM25Index(
                cachedBM25,
                projectID: projectID,
                canReadByPage: resolution.canReadByPage,
                bodyPageCount: resolution.bodyPageCount,
                fileStore: fileStore,
                fallbackManuscript: fallbackText,
                domainTerms: domainTerms
            )
            localSnapshot.bm25Index = synced
            updatedBM25 = synced
        }
        let retryResult: WriterPromptRetryResult = isRetry
            ? try WriterPromptBuilder.retryAfterTrimming(localSnapshot)
            : .prepared(try WriterPromptBuilder.prepare(localSnapshot))
        return PreparedAssembly(retryResult: retryResult, bm25Index: updatedBM25)
    }

    private func applyAssemblyOutcome(
        _ outcome: Result<PreparedAssembly, Error>,
        generation: Int,
        preparation: Preparation,
        session: ProjectSession,
        store: AppStore
    ) {
        guard prepareGeneration == generation else { return }
        isPreparing = false
        prepareTask = nil
        guard !Task.isCancelled else { return }

        switch outcome {
        case .failure(let error):
            guard !(error is CancellationError) else { return }
            retractSend(preparation.action, userMessageID: preparation.userMessageID, session: session)
            store.feedback.errorMessage = error.localizedDescription
        case .success(let preparedAssembly):
            if let updatedBM25 = preparedAssembly.bm25Index {
                session.narrative.incrementalBM25 = updatedBM25
            }
            finishPreparation(
                preparedAssembly.retryResult,
                preparation: preparation,
                session: session,
                store: store
            )
        }
    }

    private func promptSnapshot(
        action: WriterPromptAction,
        session: ProjectSession,
        store: AppStore,
        manuscript: String,
        bodyRange: PromptBodyRange,
        provider: ProviderSetting,
        excludingMessageID: String? = nil
    ) throws -> WriterPromptSnapshot {
        let plan = try WriterFlowSupport.budget(
            for: provider,
            settings: store.settings,
            thinkingCache: store.credentials.environment.thinkingCache
        )
        let workspace = session.narrative.ensureState()
        let enableToolsOverride: Bool? = provider.stream ? nil : false

        return WriterPromptSnapshot(
            action: action,
            manuscript: manuscript,
            messages: session.conversation.messages.filter { $0.id != excludingMessageID },
            config: store.settings.narrativePromptConfig,
            projectID: session.project.id,
            enabledUniverseEntryIDs: session.enabledUniverseEntryIDs,
            bodyPromptSendWhole: session.bodyPromptSendWhole,
            bodyPromptTailCodePoints: session.bodyPromptTailCodePoints,
            continuationAnchor: session.continuationAnchor,
            sceneBoundaryOffset: session.sceneBoundaryOffset,
            explicitBodyRange: bodyRange,
            inputBudget: plan.effectiveInputBudget,
            narrativeState: workspace,
            enableReadOnlyTools: enableToolsOverride,
            bm25Index: nil
        )
    }

    private func finishPreparation(
        _ result: WriterPromptRetryResult,
        preparation: Preparation,
        session: ProjectSession,
        store: AppStore
    ) {
        let plan: PromptBudget
        do {
            plan = try WriterFlowSupport.budget(
                for: preparation.provider,
                settings: store.settings,
                thinkingCache: store.credentials.environment.thinkingCache
            )
        } catch {
            abortPreparation(preparation, session: session, store: store, message: error.localizedDescription)
            return
        }
        switch result {
        case .cannotTrim:
            abortPreparation(
                preparation,
                session: session,
                store: store,
                message: "上下文放不下：裁剪正文后仍然超出模型上下文窗。可以先回退几轮对话、精简正文，或在设置里调小输出上限。"
            )
        case .stillTooLarge(let characters):
            abortPreparation(
                preparation,
                session: session,
                store: store,
                message: "上下文放不下：只保留正文末尾 \(characters) 字仍然超出模型上下文窗，请在设置里调小输出上限。"
            )
        case .prepared(let prepared):
            if prepared.estimatedInputTokens > plan.effectiveInputBudget {
                suspendForBudget(estimated: prepared.estimatedInputTokens, plan: plan, preparation: preparation)
                return
            }
            budgetAlert = nil
            suspended = nil
            commit(prepared, plan: plan, preparation: preparation, session: session, store: store)
        }
    }

    private func commit(
        _ prepared: WriterPreparedPrompt,
        plan: PromptBudget,
        preparation: Preparation,
        session: ProjectSession,
        store: AppStore
    ) {
        if case .regenerate = preparation.action {
            // 保留原有 reFoldBoundary
        } else if let newBoundary = prepared.updatedReFoldBoundary,
                  var workspace = session.narrative.state,
                  workspace.reFoldBoundary != newBoundary {
            workspace.reFoldBoundary = newBoundary
            session.narrative.noteUpdated(workspace)
        }
        switch preparation.action {
        case .send, .continuation:
            let assistant = session.conversation.beginAssistantMessage(model: preparation.provider.resolvedModel)
            run(
                client: preparation.client,
                provider: preparation.provider,
                plan: plan,
                prepared: prepared,
                session: session,
                store: store,
                messageID: assistant.id,
                isNewMessage: true,
                fallbackVariant: nil
            )
        case .regenerate(let messageID):
            guard let index = session.conversation.messages.firstIndex(where: { $0.id == messageID }),
                  session.conversation.messages[index].role == .assistant else {
                store.feedback.toast = "该助手消息已不存在"
                return
            }
            session.conversation.addVariant(to: messageID)
            run(
                client: preparation.client,
                provider: preparation.provider,
                plan: plan,
                prepared: prepared,
                session: session,
                store: store,
                messageID: messageID,
                isNewMessage: false,
                fallbackVariant: preparation.regenerateFallbackVariant
            )
        }
    }

    private func pendingAction(for action: WriterPromptAction, messages: [ChatMessage]) -> PendingAction {
        switch action {
        case .send(let instruction):
            return .send(instruction)
        case .continueWriting:
            return .continuation
        case .regenerate(let index):
            let id = messages.indices.contains(index) ? messages[index].id : ""
            return .regenerate(id)
        }
    }

    private func fallbackVariant(for action: WriterPromptAction, session: ProjectSession) -> Int? {
        guard case .regenerate(let index) = action,
              session.conversation.messages.indices.contains(index)
        else { return nil }
        return session.conversation.messages[index].selectedVariant
    }

    private func builderAction(for action: PendingAction, session: ProjectSession) -> WriterPromptAction? {
        switch action {
        case .send(let text):
            return .send(instruction: text)
        case .continuation:
            return .continueWriting
        case .regenerate(let messageID):
            guard let index = session.conversation.messages.firstIndex(where: { $0.id == messageID }) else {
                return nil
            }
            return .regenerate(beforeIndex: index)
        }
    }
}
