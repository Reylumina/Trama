import CoreModelKit
import Foundation

/// 多协议 LLM 客户端路由工厂：解析生效地址、校验鉴权要求并分发各协议客户端。
public enum LLMClientFactory {

    public static func makeClient(
        for rawProvider: ProviderSetting?,
        apiKey: String,
        environment: LLMTransportEnvironment,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)? = nil
    ) throws -> any LLMClient {
        guard let provider = rawProvider else {
            throw LLMError.notConfigured
        }
        let baseURL = provider.wireBaseURL
        guard !baseURL.isEmpty else {
            throw LLMError.badURL(provider.baseURL)
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.requiresAPIKey, trimmedKey.isEmpty {
            throw LLMError.missingAPIKey(provider.displayTitle)
        }

        let cache = environment.thinkingCache
        switch provider.kind {
        case .anthropic:
            return LLMTransportClient(
                codec: AnthropicClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    thinkingCache: cache
                ),
                environment: environment,
                onUsage: onUsage
            )
        case .gemini:
            return LLMTransportClient(
                codec: GeminiClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    thinkingCache: cache
                ),
                environment: environment,
                onUsage: onUsage
            )
        case .openAICompatible:
            switch provider.effectiveWireProtocol {
            case .chatCompletions:
                return LLMTransportClient(
                    codec: OpenAICompatibleClient(
                        baseURL: baseURL,
                        apiKey: trimmedKey,
                        provider: provider,
                        thinkingCache: cache
                    ),
                    environment: environment,
                    onUsage: onUsage
                )
            case .responses:
                return LLMTransportClient(
                    codec: OpenAIResponsesClient(
                        baseURL: baseURL,
                        apiKey: trimmedKey,
                        provider: provider,
                        thinkingCache: cache
                    ),
                    environment: environment,
                    onUsage: onUsage
                )
            case .anthropicMessages:
                return LLMTransportClient(
                    codec: AnthropicClient(
                        baseURL: baseURL,
                        apiKey: trimmedKey,
                        provider: provider,
                        thinkingCache: cache
                    ),
                    environment: environment,
                    onUsage: onUsage
                )
            }
        case .deepseek:
            if provider.effectiveWireProtocol == .anthropicMessages {
                return LLMTransportClient(
                    codec: AnthropicClient(
                        baseURL: baseURL,
                        apiKey: trimmedKey,
                        provider: provider,
                        thinkingCache: cache
                    ),
                    environment: environment,
                    onUsage: onUsage
                )
            }
            return LLMTransportClient(
                codec: OpenAICompatibleClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    thinkingCache: cache
                ),
                environment: environment,
                onUsage: onUsage
            )
        case .openRouter:
            return LLMTransportClient(
                codec: OpenAICompatibleClient(
                    baseURL: baseURL,
                    apiKey: trimmedKey,
                    provider: provider,
                    thinkingCache: cache
                ),
                environment: environment,
                onUsage: onUsage
            )
        }
    }
}
