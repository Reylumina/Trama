import CoreContextKit
import CoreLLMKit
import CoreModelKit
import Foundation

/// 双端写作台共享的预算弹窗、挂起发送与准备阶段类型（无协议转发 `typealias`）。
enum WriterFlowTypes {
    struct SuspendedSend {
        let action: PendingAction
        let userMessageID: String?
        let alert: BudgetAlert
    }

    enum BudgetDismissal {
        case inspectPrompt
        case cancel

        var retractsUserMessage: Bool { self == .cancel }
    }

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
        let action: PendingAction
        let regenerateFallbackVariant: Int?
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

/// 写作台准备/预算状态机的公共无状态辅助逻辑。
@MainActor
enum WriterFlowSupport {
    static func activeClient(store: AppStore) throws -> (any LLMClient, ProviderSetting) {
        guard let provider = store.settings.activeProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForActiveProvider()
        return (client, provider)
    }

    static func budget(for provider: ProviderSetting, settings: AppSettings, thinkingCache: ModelThinkingCache) throws -> PromptBudget {
        let window = settings.contextWindowTokens > 0
            ? settings.contextWindowTokens
            : provider.resolvedContextWindow(cache: thinkingCache)
        return try PromptBudget.make(
            settings: settings,
            model: provider.resolvedModel,
            contextWindowOverride: window
        )
    }

    static func retractSend(
        _ action: WriterFlowTypes.PendingAction,
        userMessageID: String?,
        session: ProjectSession
    ) -> String? {
        if let userMessageID {
            session.conversation.deleteMessage(userMessageID)
        }
        if case .send(let text) = action {
            return text
        }
        return nil
    }
}
