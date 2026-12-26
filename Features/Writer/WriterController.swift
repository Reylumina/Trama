// 写作台生成状态机：负责请求组装、上下文预算校验、流式增量写入、取消与重试调度。

import CoreContextKit
import CoreModelKit
import Foundation
import Observation
import CoreLLMKit
import CoreNarrativeKit

/// 码字机一次生成的完整流程。
///
/// 生成状态由 `@Observable` 类管理，生命周期脱离视图局部渲染，确保单请求约束与取消句柄的有效持有。
///
/// 流式回调调度于 MainActor 执行，确保对 `ProjectSession` 状态的增量更新处于主线程。
@MainActor
@Observable
final class WriterController: WriterStreamingHost {

    // MARK: - 对外状态

    /// 正在生成：从发起请求到最后一个增量落盘。
    var isGenerating = false

    /// 正在流式写入的助手消息 id。气泡据此显示「正在生成」。
    var streamingMessageID: String?

    /// 正在生成的正文（控制器侧缓冲）。流式期间气泡只读这里。
    var streamingText = ""

    /// 已生成字符数；增量累加，避免气泡每帧对全文做一次 `count`。
    var streamingCharacterCount = 0

    /// 气泡显示刷新的次数（按 `displayInterval` 节流）。
    var displayTick = 0

    /// 本次请求的思考过程。
    var streamingReasoning: String?
    /// 已收到的思考字符数。流式期间只靠它判断要不要刷新思考区，
    /// 不必每次刷新都比较长字符串。
    var streamingReasoningCharacterCount = 0
    /// 思考过程文本同步节流时间戳，降低长思维链逐帧字符串拷贝频率。
    @ObservationIgnored var lastReasoningSyncTime: ContinuousClock.Instant?

    /// 正在后台组装提示词。此时还没有开始生成，界面显示「整理提示词…」。
    var isPreparing = false

    /// 模型查阅前文时的轻量状态提示（空闲时为 nil）。
    var activeToolStatus: String? = nil

    private struct PreparedAssembly {
        let retryResult: WriterPromptRetryResult
        let bm25Index: ManuscriptIndex.IncrementalBM25Index?
    }

    /// 准备阶段的 Task；点停止或切页时取消。
    @ObservationIgnored var prepareTask: Task<Void, Never>?
    /// 每次开始准备或主动取消准备时 +1。旧任务晚一步收尾时靠它认出自己已经过期，
    /// 不去改新一轮的 `isPreparing` / `prepareTask`。
    @ObservationIgnored var prepareGeneration = 0

    /// 非 nil 时弹上下文预算提示；由视图观察后弹 alert。
    var budgetAlert: BudgetAlert?

    /// 发送未成功时保留用户输入指令，便于输入框还原。
    var instructionToRestore: String?

    /// 预算不足时挂起的发送，供 `WriterControllerCore` 维护。
    var suspended: SuspendedSend?

    /// 取消后台组装任务，供共享的 `stop()` 调用。
    func cancelPrepareAssembly() {
        prepareTask?.cancel()
        prepareTask = nil
    }

    // MARK: - 内部状态

    @ObservationIgnored var task: Task<Void, Never>?
    /// 当前正在流式写入的会话弱引用，供后台任务到期回调同步落盘增量。
    @ObservationIgnored weak var activeStreamingSession: ProjectSession?
    /// 还没写进 session 的增量。攒着，按 `flushInterval` 批量落。
    @ObservationIgnored var pendingDelta = ""
    @ObservationIgnored var reasoningBuffer = ""
    @ObservationIgnored var reasoningBufferCharacterCount = 0
    @ObservationIgnored var flushTask: Task<Void, Never>?
    /// 还没显示到气泡上的增量。按 `displayInterval` 刷新，避免一个 token 一帧。
    @ObservationIgnored var displayBuffer = ""
    /// `displayBuffer` 的字符数，增量维护。
    @ObservationIgnored var displayCharacterCount = 0
    @ObservationIgnored var displayTask: Task<Void, Never>?
    /// 切后台后向系统申请的额外执行时间租约；生成结束或过期时归还。
    @ObservationIgnored var backgroundLease: (any BackgroundTaskLease)?
    /// 系统收回后台时间：收尾时把消息标成中断。
    @ObservationIgnored var backgroundExpired = false
    /// 落盘间隔：只为防崩溃丢字，不驱动界面。
    let flushInterval: Duration = .seconds(3)

    /// 用户按过停止。流正常结束（没抛错）时也要按取消处理。
    var stopRequested = false

    // MARK: - 入口

    /// 发送一条指令。返回 false 表示请求根本没发出去（没配置供应方等），
    /// 视图据此把输入框里的文字还回去。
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

    /// 续写：不带用户输入，从正文末尾继续生成；最近一条普通助手回复会以 assistant 片段回灌。
    func continueWriting(session: ProjectSession, store: AppStore) {
        guard !isGenerating, !isPreparing else { return }
        _ = start(
            action: .continueWriting,
            session: session,
            store: store,
            bodyRange: .full
        )
    }

    /// 重新生成某条助手回复：旧内容留作上一个版本，新内容写进新版本。
    func regenerate(messageID: String, session: ProjectSession, store: AppStore) {
        guard !isGenerating, !isPreparing else { return }
        guard let index = session.payload.messages.firstIndex(where: { $0.id == messageID }),
              session.payload.messages[index].role == .assistant else {
            store.feedback.toast = "该助手消息已不存在"
            return
        }
        session.clearInterrupted(messageID)
        let previousVariant = session.payload.messages[index].selectedVariant
        _ = start(
            action: .regenerate(beforeIndex: index),
            session: session,
            store: store,
            bodyRange: .full,
            regenerateFallbackVariant: previousVariant
        )
    }

    /// 预算弹窗里点「裁剪正文后重试」。
    func retryAfterTrimming(session: ProjectSession, store: AppStore) {
        performRetryAfterTrimming(session: session, store: store) { suspended in
            guard let builderAction = builderAction(for: suspended.action, session: session) else {
                return nil
            }
            return start(
                action: builderAction,
                session: session,
                store: store,
                bodyRange: .full,
                retry: suspended.action,
                preparedUserMessageID: suspended.userMessageID
            )
        }
    }

    // MARK: - 准备与提交

    private func resolveInlineManuscript(for session: ProjectSession) -> InlineManuscriptResolution {
        let canReadByPage = session.canReadByPage
        let bodyPageCount = session.bodyPageCount
        let needsFullInBackground = canReadByPage && bodyPageCount > 0
            && (session.payload.continuationAnchor != nil
                || session.payload.bodyPromptSendWhole
                || (session.payload.sceneBoundaryOffset ?? 0) > 0)
        let inlineManuscript: String
        if needsFullInBackground {
            inlineManuscript = ""
        } else if canReadByPage && bodyPageCount > 0 {
            let tailLimit = max(12_000, session.payload.bodyPromptTailCodePoints * 2)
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

    /// 拍快照、后台组装、回主线程提交。返回 false 表示连请求都没开始。
    private func start(
        action: WriterPromptAction,
        session: ProjectSession,
        store: AppStore,
        bodyRange: PromptLibrary.BodyRange,
        retry: PendingAction? = nil,
        regenerateFallbackVariant: Int? = nil,
        preparedUserMessageID: String? = nil
    ) -> Bool {
        do {
            let (client, provider) = try activeClient(store: store)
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
            // 提前持久化用户指令消息，防止后台准备阶段进程退出丢失内容；
            // 历史快照已排重，重试场景复用既有记录。
            var userMessageID = preparedUserMessageID
            if userMessageID == nil, case .send(let instruction) = action {
                userMessageID = session.addUserMessage(instruction).id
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
        // 提示词组装、分页正文拼装与按页 BM25F 索引增量更新都在后台线程执行。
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
        // 忽略过期批次或已取消的准备回调，防止状态竞争。
        guard prepareGeneration == generation else { return }
        isPreparing = false
        prepareTask = nil
        guard !Task.isCancelled else { return }

        switch outcome {
        case .failure(let error):
            guard !(error is CancellationError) else { return }
            retractSend(
                preparation.action,
                userMessageID: preparation.userMessageID,
                session: session
            )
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

    /// 主线程拍值类型快照；组装工作不碰会话对象。
    ///
    /// 完成上下文预算推导：若窗口大小低于基础输出需求则抛出异常中断请求。
    private func promptSnapshot(
        action: WriterPromptAction,
        session: ProjectSession,
        store: AppStore,
        manuscript: String,
        bodyRange: PromptLibrary.BodyRange,
        provider: ProviderSetting,
        excludingMessageID: String? = nil
    ) throws -> WriterPromptSnapshot {
        let plan = try budget(for: provider, settings: store.settings)
        let workspace = session.narrative.ensureState()
        let enableToolsOverride: Bool? = provider.stream ? nil : false

        return WriterPromptSnapshot(
            action: action,
            manuscript: manuscript,
            // 预算重试时排除当前已持久化的用户指令消息，避免重复追加。
            messages: session.payload.messages.filter { $0.id != excludingMessageID },
            settings: store.settings,
            projectID: session.project.id,
            enabledUniverseEntryIDs: session.payload.enabledUniverseEntryIDs,
            bodyPromptSendWhole: session.payload.bodyPromptSendWhole,
            bodyPromptTailCodePoints: session.payload.bodyPromptTailCodePoints,
            continuationAnchor: session.payload.continuationAnchor,
            sceneBoundaryOffset: session.payload.sceneBoundaryOffset,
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
            plan = try budget(for: preparation.provider, settings: store.settings)
        } catch {
            abortPreparation(
                preparation,
                session: session,
                store: store,
                message: error.localizedDescription
            )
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
                suspendForBudget(
                    estimated: prepared.estimatedInputTokens,
                    plan: plan,
                    preparation: preparation
                )
                return
            }
            budgetAlert = nil
            suspended = nil
            commit(
                prepared,
                plan: plan,
                preparation: preparation,
                session: session,
                store: store
            )
        }
    }

    private func commit(
        _ prepared: WriterPreparedPrompt,
        plan: PromptBudget,
        preparation: Preparation,
        session: ProjectSession,
        store: AppStore
    ) {
        // 仅在前进发送/续写时推进 ReFold 边界，重新生成旧消息时不得将持久化边界向回截短。
        if case .regenerate = preparation.action {
            // 保留原有 reFoldBoundary
        } else if let newBoundary = prepared.updatedReFoldBoundary,
                  var workspace = session.narrative.state,
                  workspace.reFoldBoundary != newBoundary {
            workspace.reFoldBoundary = newBoundary
            session.narrative.noteUpdated(workspace)
        }
        switch preparation.action {
        case .send:
            // 用户气泡在准备阶段已经落盘，这里只接助手回复。
            let assistant = session.beginAssistantMessage(
                model: preparation.provider.resolvedModel
            )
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
        case .continuation:
            let assistant = session.beginAssistantMessage(
                model: preparation.provider.resolvedModel
            )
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
            guard let index = session.payload.messages.firstIndex(where: {
                $0.id == messageID
            }), session.payload.messages[index].role == .assistant else {
                store.feedback.toast = "该助手消息已不存在"
                return
            }
            // 新版本是空的并被选中，后面的 appendDelta 会写进它。
            session.addVariant(to: messageID)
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

    /// 快照里的动作 ↔ 预算弹窗挂起的动作。
    private func pendingAction(
        for action: WriterPromptAction,
        messages: [ChatMessage]
    ) -> PendingAction {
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

    /// 重新生成失败时要回退到的旧版本下标。
    private func fallbackVariant(
        for action: WriterPromptAction,
        session: ProjectSession
    ) -> Int? {
        guard case .regenerate(let index) = action,
              session.payload.messages.indices.contains(index)
        else { return nil }
        return session.payload.messages[index].selectedVariant
    }

    private func builderAction(
        for action: PendingAction,
        session: ProjectSession
    ) -> WriterPromptAction? {
        switch action {
        case .send(let text):
            return .send(instruction: text)
        case .continuation:
            return .continueWriting
        case .regenerate(let messageID):
            guard let index = session.payload.messages.firstIndex(where: {
                $0.id == messageID
            }) else { return nil }
            return .regenerate(beforeIndex: index)
        }
    }

}
