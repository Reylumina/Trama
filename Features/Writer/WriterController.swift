// 写作台生成状态机：负责请求组装、上下文预算校验、流式增量写入、取消与重试调度。

import Foundation
import Observation
import UIKit

/// 码字机一次生成的完整流程。
///
/// 生成状态由 `@Observable` 类管理，生命周期脱离视图局部渲染，确保单请求约束与取消句柄的有效持有。
///
/// 流式回调调度于 MainActor 执行，确保对 `ProjectSession` 状态的增量更新处于主线程。
@MainActor
@Observable
final class WriterController {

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
    private(set) var isPreparing = false

    /// 模型查阅前文时的轻量状态提示（空闲时为 nil）。
    var activeToolStatus: String? = nil

    private struct PreparedAssembly {
        let retryResult: WriterPromptRetryResult
        let bm25Index: ManuscriptIndex.IncrementalBM25Index?
    }

    /// 准备阶段的 Task；点停止或切页时取消。
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    /// 后台组装任务句柄；取消操作显式触发该句柄以防止旧任务并发运行。
    @ObservationIgnored private var prepareAssemblyTask: Task<PreparedAssembly, Error>?
    /// 每次开始准备或主动取消准备时 +1。旧任务晚一步收尾时靠它认出自己已经过期，
    /// 不去改新一轮的 `isPreparing` / `prepareTask`。
    @ObservationIgnored private var prepareGeneration = 0

    /// 非 nil 时弹上下文预算提示；由视图观察后弹 alert。
    private(set) var budgetAlert: BudgetAlert?

    /// 发送未成功时保留用户输入指令，便于输入框还原。
    private(set) var instructionToRestore: String?

    /// 视图取走指令后清空，避免重复回填。
    func consumeInstructionToRestore() -> String? {
        defer { instructionToRestore = nil }
        return instructionToRestore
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
    /// 切后台后向系统申请的额外执行时间；生成结束或过期时归还。
    @ObservationIgnored var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// 系统收回后台时间：收尾时把消息标成中断。
    @ObservationIgnored var backgroundExpired = false
    /// 落盘间隔：只为防崩溃丢字，不驱动界面。
    let flushInterval: Duration = .seconds(3)

    /// 界面刷新间隔：默认 33ms（约 30 帧/秒），低电量或机身过热时自动降频以省电控温。
    var displayInterval: Duration {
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

    /// 预算不足时挂起的发送。
    ///
    /// 用户气泡在弹窗期间保留在会话中，仅在取消或重试失败时收回，
    /// 「查看提示词回看」只是离开弹窗，挂起状态原样保留，回来后再弹一次确认。
    private struct SuspendedSend {
        let action: PendingAction
        /// 已经落盘的用户气泡；重试时复用它，不再加第二条。
        let userMessageID: String?
        /// 弹窗内容，回看结束后重新弹出时用同一份。
        let alert: BudgetAlert
    }

    private var suspended: SuspendedSend?

    /// 预算弹窗的关闭方式。
    enum BudgetDismissal {
        /// 先去看提示词回看：挂起的发送和用户气泡都保留。
        case inspectPrompt
        /// 用户明确取消：收回用户气泡，把指令还给输入框。
        case cancel

        /// 是否收回已经落盘的用户气泡。只有明确取消才收。
        var retractsUserMessage: Bool { self == .cancel }
    }

    /// 用户按过停止。流正常结束（没抛错）时也要按取消处理。
    var stopRequested = false

    /// 上下文预算提示的内容。字段都在弹窗前算好，避免视图里再读供应方。
    struct BudgetAlert: Identifiable, Equatable {
        let id = UUID()
        let estimated: Int
        let limit: Int
        let window: Int
        let reserve: Int

        var message: String {
            """
            模型上下文窗不足以同时预留输出和安全空间。
            本轮提示词与正文估算约 \(estimated) tokens，安全输入上限约 \(limit) tokens（上下文窗 \(window) tokens，为输出预留 \(reserve) tokens）。
            可以只把正文末尾的部分发给模型后重试，正文本身不会被改动。
            """
        }
    }

    private enum PendingAction {
        case send(String)
        case regenerate(String)
        case continuation
    }

    /// 某条消息是否正在被流式写入。
    func isStreaming(_ messageID: String) -> Bool {
        isGenerating && streamingMessageID == messageID
    }

    #if DEBUG
    /// 截图流水线用：把控制器置成“正在流式”的静态状态，不发起网络请求。
    ///
    /// 这样 CI 能真的渲染一次 `StreamingTextView`，验证增量文本的排版与高度，
    /// 而不是只验证普通气泡。
    func debugStartPreview(text: String, messageID: String) {
        isGenerating = true
        streamingMessageID = messageID
        streamingText = text
        streamingCharacterCount = text.count
        streamingReasoning = nil
    }
    #endif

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
            store.toast = "该助手消息已不存在"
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

    /// 生成或准备中：界面上的编辑/删除动作都要禁用。
    var isBusy: Bool { isGenerating || isPreparing }

    /// 停止：准备阶段取消组装，生成阶段取消流。
    func stop() {
        if isPreparing {
            prepareGeneration &+= 1
            prepareTask?.cancel()
            prepareTask = nil
            // 显式取消后台组装任务，防止重发请求时出现并发执行。
            prepareAssemblyTask?.cancel()
            prepareAssemblyTask = nil
            isPreparing = false
            // 指令在准备开始时已经作为用户气泡落盘，这里不再把它吐回输入框，
            // 否则会和气泡里的同一句话重复。
            return
        }
        guard isGenerating else { return }
        stopRequested = true
        task?.cancel()
    }

    /// 预算弹窗的所有关闭路径都走这里，避免视图和控制器各改一半状态。
    ///
    /// - `.inspectPrompt`：只是先去看提示词回看，挂起的发送和用户气泡都保留；
    /// - `.cancel`：用户明确取消，收回用户气泡并把指令还给输入框。
    func dismissBudget(_ intent: BudgetDismissal, session: ProjectSession) {
        if intent.retractsUserMessage, let suspended {
            retractSend(
                suspended.action,
                userMessageID: suspended.userMessageID,
                session: session
            )
            self.suspended = nil
        }
        budgetAlert = nil
    }

    /// 看完提示词回看回到创作页：挂起的发送还在，重新弹一次预算确认。
    func republishBudgetAlert() {
        guard let suspended else { return }
        budgetAlert = suspended.alert
    }

    /// 预算弹窗里点「裁剪正文后重试」。
    ///
    /// 裁剪与重新组装都放后台；用户气泡沿用弹窗前那一条，不再新增，
    /// 失败时才收回并把指令还给输入框。
    func retryAfterTrimming(session: ProjectSession, store: AppStore) {
        guard let suspended else {
            budgetAlert = nil
            return
        }
        guard let builderAction = builderAction(for: suspended.action, session: session) else {
            budgetAlert = nil
            self.suspended = nil
            retractSend(
                suspended.action,
                userMessageID: suspended.userMessageID,
                session: session
            )
            store.errorMessage = "上下文预算信息已过期，请重新发送。"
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
        if started {
            // 重试接管了那条用户气泡：挂起状态到此为止，后面的失败由
            // `finishPreparation` 用 `Preparation` 里的回执处理。
            budgetAlert = nil
            self.suspended = nil
        } else {
            // 连请求都没开始：收回挂起的用户气泡，把指令还给输入框。
            budgetAlert = nil
            self.suspended = nil
            retractSend(
                suspended.action,
                userMessageID: suspended.userMessageID,
                session: session
            )
        }
    }

    /// 这次发送没成：收回提前落盘的用户气泡，把指令还给输入框（只有「发送」有文本）。
    private func retractSend(
        _ action: PendingAction,
        userMessageID: String?,
        session: ProjectSession
    ) {
        if let userMessageID {
            session.deleteMessage(userMessageID)
        }
        if case .send(let text) = action {
            instructionToRestore = text
        }
    }

    // MARK: - 准备与提交

    private struct Preparation {
        /// 预算弹窗挂起的动作；提交成功前不清。
        let action: PendingAction
        /// 重新生成时旧版本的下标；生成成功后才加新版本。
        let regenerateFallbackVariant: Int?
        /// 发送时提前落盘的用户气泡。预算弹窗取消或准备失败时删掉它。
        let userMessageID: String?
        let client: any LLMClient
        let provider: ProviderSetting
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
            let manuscriptLength = session.manuscriptUTF16Length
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

            let snapshot = try promptSnapshot(
                action: action,
                session: session,
                store: store,
                manuscript: inlineManuscript,
                bodyRange: bodyRange,
                provider: provider,
                excludingMessageID: preparedUserMessageID
            )
            // 提前将用户指令消息持久化，防止后台准备阶段进程退出丢失内容；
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
                && manuscriptLength > max(2_000, snapshot.bodyPromptTailCodePoints)
            let cachedBM25 = shouldSyncBM25 ? session.cachedBM25Index() : nil
            let domainTerms = shouldSyncBM25 ? session.narrativeDomainTerms() : []
            let projectID = session.project.id
            let fileStore = store.fileStore
            let fallbackText = canReadByPage && bodyPageCount > 0 ? nil : inlineManuscript

            isPreparing = true
            prepareGeneration &+= 1
            let generation = prepareGeneration
            prepareTask?.cancel()
            prepareAssemblyTask?.cancel()
            // 提示词组装、分页正文拼装与按页 BM25F 索引增量更新都在后台线程执行，绝不阻塞主线程或破坏分页窗口。
            let assembly = Task.detached(priority: .userInitiated) { () throws -> PreparedAssembly in
                var localSnapshot = snapshot
                if needsFullInBackground {
                    let pages = ProjectSession.loadManuscriptPages(
                        projectID: projectID,
                        canReadByPage: canReadByPage,
                        bodyPageCount: bodyPageCount,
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
                        canReadByPage: canReadByPage,
                        bodyPageCount: bodyPageCount,
                        fileStore: fileStore,
                        fallbackManuscript: fallbackText,
                        domainTerms: domainTerms
                    )
                    localSnapshot.bm25Index = synced
                    updatedBM25 = synced
                }
                let retryResult: WriterPromptRetryResult
                if retry == nil {
                    retryResult = .prepared(
                        try WriterPromptBuilder.prepareCancellable(localSnapshot)
                    )
                } else {
                    retryResult = try WriterPromptBuilder.retryAfterTrimming(localSnapshot)
                }
                return PreparedAssembly(retryResult: retryResult, bm25Index: updatedBM25)
            }
            prepareAssemblyTask = assembly
            prepareTask = Task { @MainActor [weak self] in
                let preparedAssembly: PreparedAssembly
                do {
                    preparedAssembly = try await assembly.value
                } catch {
                    // 忽略过期批次的准备回调，防止状态竞争。
                    guard let self, self.prepareGeneration == generation else { return }
                    self.prepareAssemblyTask = nil
                    self.isPreparing = false
                    self.prepareTask = nil
                    // 取消来自 stop()/重发：状态已经复位，不提交半成品、不弹错。
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    self.retractSend(
                        preparation.action,
                        userMessageID: preparation.userMessageID,
                        session: session
                    )
                    store.errorMessage = error.localizedDescription
                    return
                }
                guard let self,
                      self.prepareGeneration == generation,
                      !Task.isCancelled else { return }
                self.prepareAssemblyTask = nil
                self.isPreparing = false
                self.prepareTask = nil
                if let updatedBM25 = preparedAssembly.bm25Index {
                    session.storeBM25Index(updatedBM25)
                }
                self.finishPreparation(
                    preparedAssembly.retryResult,
                    preparation: preparation,
                    session: session,
                    store: store
                )
            }
            return true
        } catch {
            store.errorMessage = error.localizedDescription
            return false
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
        let workspace = session.ensureNarrativeState()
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
            // 预算推导异常时中止发送，回滚预存消息与挂起状态并抛出错误。
            budgetAlert = nil
            suspended = nil
            retractSend(
                preparation.action,
                userMessageID: preparation.userMessageID,
                session: session
            )
            store.errorMessage = error.localizedDescription
            return
        }
        switch result {
        case .cannotTrim:
            budgetAlert = nil
            suspended = nil
            retractSend(
                preparation.action,
                userMessageID: preparation.userMessageID,
                session: session
            )
            store.errorMessage = "上下文放不下：裁剪正文后仍然超出模型上下文窗。可以先回退几轮对话、精简正文，或在设置里调小输出上限。"
        case .stillTooLarge(let characters):
            budgetAlert = nil
            suspended = nil
            retractSend(
                preparation.action,
                userMessageID: preparation.userMessageID,
                session: session
            )
            store.errorMessage = "上下文放不下：只保留正文末尾 \(characters) 字仍然超出模型上下文窗，请在设置里调小输出上限。"
        case .prepared(let prepared):
            if prepared.estimatedInputTokens > plan.effectiveInputBudget {
                // 气泡保留：弹窗只决定「怎么发」，用户点取消才收回。
                let alert = BudgetAlert(
                    estimated: prepared.estimatedInputTokens,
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
                  var workspace = session.narrativeState,
                  workspace.reFoldBoundary != newBoundary {
            workspace.reFoldBoundary = newBoundary
            session.noteNarrativeStateUpdated(workspace)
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
                store.toast = "该助手消息已不存在"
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

    // MARK: - 上下文预算

    func activeClient(store: AppStore) throws -> (any LLMClient, ProviderSetting) {
        guard let provider = store.settings.activeProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForActiveProvider()
        return (client, provider)
    }

    /// 预算推导：`effectiveInputBudget = min(inputBudget, contextWindow - outputBudget - 1024)`。
    ///
    /// 上下文窗口无法容纳输出预算时抛出异常，由上层统一处理错误并终止请求。
    func budget(for provider: ProviderSetting, settings: AppSettings) throws -> PromptBudget {
        let window = settings.contextWindowTokens > 0
            ? settings.contextWindowTokens
            : TokenEstimator.contextWindow(for: provider.resolvedModel)
        return try PromptBudget.make(
            settings: settings,
            model: provider.resolvedModel,
            contextWindowOverride: window
        )
    }

}
