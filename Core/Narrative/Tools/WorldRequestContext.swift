import CoreModelKit
import Foundation
import CoreLLMKit
import CoreNarrativeKit

/// 世界流程里需要把原始响应交给 UI 展示时用的错误。
struct WorldRunError: LocalizedError {
    let message: String
    var rawResponse: String? = nil

    var errorDescription: String? { message }
}

/// 世界任务共用的一次性请求上下文：当前服务商、客户端与统一请求参数。
///
/// 统一构建 `LLMRequest` 与获取 activeProvider，各工作流专注于上下文消息与截断控制。
struct WorldRequestContext {
    let client: any LLMClient
    let provider: ProviderSetting

    @MainActor
    static func make(store: AppStore) throws -> Self {
        guard let provider = store.settings.activeProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForActiveProvider()
        return Self(client: client, provider: provider)
    }

    @MainActor
    static func makeForNarrativeSync(store: AppStore) throws -> Self {
        guard let provider = store.narrativeSyncProvider else {
            throw LLMError.notConfigured
        }
        let client = try store.clientForNarrativeSync()
        return Self(client: client, provider: provider)
    }

    static let structuredTaskTemperature: Double = 0.2

    /// 结构化世界任务请求：关闭思考、截断即失败，并由调用方按任务指定采样温度。
    ///
    /// 统一调用此处，确保 `maxTokens` 满足大批量 JSON 结构输出需求。
    static func request(
        provider: ProviderSetting,
        messages: [LLMMessage],
        failOnLength: Bool = true,
        thinkingIntent: ThinkingIntent = .disabled,
        temperature: Double = structuredTaskTemperature,
        maxTokens: Int = NarrativeConfig.Sync.stageMaxTokens,
        responseFormat: LLMResponseFormat? = nil
    ) -> LLMRequest {
        LLMRequest(
            model: provider.resolvedModel,
            messages: messages,
            stream: false,
            temperature: temperature,
            maxTokens: max(provider.maxTokens, maxTokens),
            thinkingIntent: thinkingIntent,
            failOnLength: failOnLength,
            responseFormat: responseFormat
        )
    }

    /// 摘要模型留空时跟随当前服务商；传入 provider 只覆盖本次请求。
    func complete(
        _ messages: [LLMMessage],
        provider providerOverride: ProviderSetting? = nil,
        failOnLength: Bool = false,
        thinkingIntent: ThinkingIntent = .inherit
    ) async throws -> String {
        let target = providerOverride ?? provider
        return try await client.complete(
            Self.request(
                provider: target,
                messages: messages,
                failOnLength: failOnLength,
                thinkingIntent: thinkingIntent
            )
        )
    }

    /// 纯文本后台任务请求（如金字塔摘要巩固），显式声明 `.text` 响应格式。
    func completePlainText(
        _ messages: [LLMMessage],
        temperature: Double = Self.structuredTaskTemperature,
        maxTokens: Int = NarrativeConfig.Sync.stageMaxTokens,
        maxAttempts: Int = 3
    ) async throws -> String {
        let request = Self.request(
            provider: provider,
            messages: messages,
            failOnLength: true,
            thinkingIntent: .disabled,
            temperature: temperature,
            maxTokens: maxTokens,
            responseFormat: .text
        )
        return try await Self.completeWithBackoff(
            client: client,
            request: request,
            maxAttempts: maxAttempts
        )
    }

    /// 结构化 JSON 同步请求统一走退避重试：固定关闭思考、完整输出门控与 JSON 响应格式契约。
    func completeStructured(
        _ messages: [LLMMessage],
        temperature: Double = Self.structuredTaskTemperature,
        maxTokens: Int = NarrativeConfig.Sync.stageMaxTokens,
        maxAttempts: Int = 3,
        responseFormat: LLMResponseFormat = .jsonObject
    ) async throws -> String {
        let request = Self.request(
            provider: provider,
            messages: messages,
            failOnLength: true,
            thinkingIntent: .disabled,
            temperature: temperature,
            maxTokens: maxTokens,
            responseFormat: responseFormat
        )
        return try await Self.completeWithBackoff(
            client: client,
            request: request,
            maxAttempts: maxAttempts
        )
    }

    /// 对 HTTP 429 / 5xx 及瞬态网络错误执行有界指数退避重试，避免长篇同步因单次限流中断。
    static func completeWithBackoff(
        client: any LLMClient,
        request: LLMRequest,
        maxAttempts: Int = 3
    ) async throws -> String {
        var attempt = 0
        var delayMs = 1_500
        while true {
            attempt += 1
            do {
                return try await client.complete(request)
            } catch {
                if error.isLLMCancellation || attempt >= maxAttempts || !isTransientRetryable(error) {
                    throw error
                }
                let jitteredDelayMs = Int(
                    (Double(delayMs) * Double.random(in: 0.75...1.25)).rounded()
                )
                try await Task.sleep(for: .milliseconds(jitteredDelayMs))
                delayMs = min(delayMs * 2, 12_000)
            }
        }
    }

    private static func isTransientRetryable(_ error: Error) -> Bool {
        if let llm = error as? LLMError {
            if case .http(let status, _) = llm {
                return status == 429 || (500...599).contains(status)
            }
            return false
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    func completeOrThrow(
        _ messages: [LLMMessage],
        provider providerOverride: ProviderSetting? = nil,
        failOnLength: Bool = false,
        errorPrefix: String
    ) async throws -> String {
        do {
            let raw = try await complete(
                messages,
                provider: providerOverride,
                failOnLength: failOnLength
            )
            try Task.checkCancellation()
            return raw
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if error.isLLMCancellation { throw CancellationError() }
            throw WorldRunError(message: "\(errorPrefix)：\(error.localizedDescription)")
        }
    }
}
