import CoreContextKit
import CoreModelKit
import Foundation
import CoreLLMKit

/// 共享写作控制逻辑依赖的宿主状态与取消入口。
@MainActor
protocol WriterStreamingHost: AnyObject {
    typealias SuspendedSend = WriterStreamingShared.SuspendedSend
    typealias BudgetDismissal = WriterStreamingShared.BudgetDismissal
    typealias BudgetAlert = WriterStreamingShared.BudgetAlert
    typealias PendingAction = WriterStreamingShared.PendingAction
    typealias Preparation = WriterStreamingShared.Preparation
    typealias InlineManuscriptResolution = WriterStreamingShared.InlineManuscriptResolution
    typealias WriterStreamRoundOutcome = WriterStreamingShared.WriterStreamRoundOutcome

    var isGenerating: Bool { get set }
    var streamingMessageID: String? { get set }
    var streamingText: String { get set }
    var streamingCharacterCount: Int { get set }
    var streamingReasoning: String? { get set }
    var isPreparing: Bool { get set }
    var prepareTask: Task<Void, Never>? { get set }
    var prepareGeneration: Int { get set }
    var task: Task<Void, Never>? { get set }
    var stopRequested: Bool { get set }
    var budgetAlert: WriterStreamingShared.BudgetAlert? { get set }
    var instructionToRestore: String? { get set }
    var suspended: WriterStreamingShared.SuspendedSend? { get set }
    var displayTick: Int { get set }
    var streamingReasoningCharacterCount: Int { get set }
    var lastReasoningSyncTime: ContinuousClock.Instant? { get set }
    var activeToolStatus: String? { get set }
    var activeStreamingSession: ProjectSession? { get set }
    var pendingDelta: String { get set }
    var reasoningBuffer: String { get set }
    var reasoningBufferCharacterCount: Int { get set }
    var flushTask: Task<Void, Never>? { get set }
    var displayBuffer: String { get set }
    var displayCharacterCount: Int { get set }
    var displayTask: Task<Void, Never>? { get set }
    var backgroundLease: (any BackgroundTaskLease)? { get set }
    var backgroundExpired: Bool { get set }
    var flushInterval: Duration { get }

    func cancelPrepareAssembly()
}

/// 双端写作台共享的预算与准备状态类型。
enum WriterStreamingShared {
    /// 预算不足时挂起的发送。
    ///
    /// 用户气泡在弹窗期间保留在会话中，仅在取消或重试失败时收回；
    /// 「查看提示词回看」只是离开弹窗，挂起状态原样保留，回来后再弹一次确认。
    struct SuspendedSend {
        let action: PendingAction
        /// 已经落盘的用户气泡；重试时复用它，不再加第二条。
        let userMessageID: String?
        /// 弹窗内容，回看结束后重新弹出时用同一份。
        let alert: BudgetAlert
    }

    /// 预算弹窗的关闭方式。
    enum BudgetDismissal {
        /// 先去看提示词回看：挂起的发送和用户气泡都保留。
        case inspectPrompt
        /// 用户明确取消：收回用户气泡，把指令还给输入框。
        case cancel

        /// 是否收回已经落盘的用户气泡。只有明确取消才收。
        var retractsUserMessage: Bool { self == .cancel }
    }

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

    enum PendingAction {
        case send(String)
        case regenerate(String)
        case continuation
    }

    struct Preparation {
        /// 预算弹窗挂起的动作；提交成功前不清。
        let action: PendingAction
        /// 重新生成时旧版本的下标；生成成功后才加新版本。
        let regenerateFallbackVariant: Int?
        /// 发送时提前落盘的用户气泡。预算弹窗取消或准备失败时删掉它。
        let userMessageID: String?
        let client: any LLMClient
        let provider: ProviderSetting
    }

    struct InlineManuscriptResolution {
        let canReadByPage: Bool
        let bodyPageCount: Int
        let needsFullInBackground: Bool
        let inlineManuscript: String
    }
}

/// 保留 `WriterController` 上的嵌套类型访问方式。
extension WriterController {
    typealias SuspendedSend = WriterStreamingShared.SuspendedSend
    typealias BudgetDismissal = WriterStreamingShared.BudgetDismissal
    typealias BudgetAlert = WriterStreamingShared.BudgetAlert
    typealias PendingAction = WriterStreamingShared.PendingAction
    typealias Preparation = WriterStreamingShared.Preparation
    typealias InlineManuscriptResolution = WriterStreamingShared.InlineManuscriptResolution
    typealias WriterStreamRoundOutcome = WriterStreamingShared.WriterStreamRoundOutcome
}

/// 双端共用的写作台预算控制、取消收尾、挂起发送与公共查询。
@MainActor
extension WriterStreamingHost {

    // MARK: - 状态查询与刷新节奏

    /// 视图取走指令后清空，避免重复回填。
    func consumeInstructionToRestore() -> String? {
        defer { instructionToRestore = nil }
        return instructionToRestore
    }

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

    /// 某条消息是否正在被流式写入。
    func isStreaming(_ messageID: String) -> Bool {
        isGenerating && streamingMessageID == messageID
    }

    /// 生成或准备中：界面上的编辑/删除动作都要禁用。
    var isBusy: Bool { isGenerating || isPreparing }

    #if DEBUG
    /// 截图流水线用：把控制器置成“正在流式”的静态状态，不发起网络请求。
    ///
    /// 这样能真的渲染一次 `StreamingTextView`，验证增量文本的排版与高度，
    /// 而不是只验证普通气泡。
    func debugStartPreview(text: String, messageID: String) {
        isGenerating = true
        streamingMessageID = messageID
        streamingText = text
        streamingCharacterCount = text.count
        streamingReasoning = nil
    }
    #endif

    // MARK: - 取消与预算控制

    /// 停止：准备阶段取消组装，生成阶段取消流。
    func stop() {
        if isPreparing {
            prepareGeneration &+= 1
            prepareTask?.cancel()
            prepareTask = nil
            // 显式取消后台组装任务，防止重发请求时出现并发执行。
            cancelPrepareAssembly()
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

    /// 看完提示词回看回到当前页：挂起的发送还在，重新弹一次预算确认。
    func republishBudgetAlert() {
        guard let suspended else { return }
        budgetAlert = suspended.alert
    }

    /// 预算弹窗里点「裁剪正文后重试」的公共执行骨架。
    ///
    /// 裁剪与重新组装都放后台；用户气泡沿用弹窗前那一条，不再新增，
    /// 失败时才收回并把指令还给输入框。
    func performRetryAfterTrimming(
        session: ProjectSession,
        store: AppStore,
        restart: (SuspendedSend) -> Bool?
    ) {
        guard let suspended else {
            budgetAlert = nil
            return
        }
        guard let started = restart(suspended) else {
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
        budgetAlert = nil
        self.suspended = nil
        if !started {
            // 连请求都没开始：收回挂起的用户气泡，把指令还给输入框。
            retractSend(
                suspended.action,
                userMessageID: suspended.userMessageID,
                session: session
            )
        }
    }

    /// 准备失败或超预算不可裁剪时，清理挂起状态、收回用户气泡并展示错误。
    func abortPreparation(
        _ preparation: Preparation,
        session: ProjectSession,
        store: AppStore,
        message: String
    ) {
        budgetAlert = nil
        suspended = nil
        retractSend(
            preparation.action,
            userMessageID: preparation.userMessageID,
            session: session
        )
        store.errorMessage = message
    }

    /// 估算输入超出预算时挂起当前发送并触发预算确认弹窗。
    func suspendForBudget(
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

    /// 这次发送没成：收回提前落盘的用户气泡，把指令还给输入框（只有「发送」有文本）。
    func retractSend(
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

    // MARK: - 供应方与上下文预算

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
