import CoreContextKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Anthropic Messages API 纯编解码器（`/v1/messages`）。
///
/// 鉴权：默认 `x-api-key`（兼容端点按配置改用 `Authorization: Bearer`）+ `anthropic-version: 2026-10-21`。
/// 流式：SSE `content_block_delta`（`text_delta` / `thinking_delta`）、
/// `message_delta`（`stop_reason`）与 `message_stop`。
public struct AnthropicClient: LLMWireCodec {
    public static let apiVersion = "2026-10-21"
    public static let minimumCacheTokens = 512

    private let baseURL: String
    private let apiKey: String
    public let provider: ProviderSetting
    private let thinkingCache: ModelThinkingCache

    public var probeFallbackModel: String? {
        provider.kind == .anthropic ? ModelCatalog.latest(for: .anthropic) : nil
    }
    public var probeMaxTokens: Int { 16 }
    public var emptyResponseDetail: String { "Anthropic 未返回任何文本块" }
    public var usesThinkTagSplitter: Bool { false }

    public init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting,
        thinkingCache: ModelThinkingCache = .shared
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.provider = provider
        self.thinkingCache = thinkingCache
    }

    // MARK: - URL 与请求头

    private func makeRequest(
        v1Subpath: String,
        base: String? = nil,
        body: Data?,
        accept: String = "application/json",
        attemptId: String? = nil
    ) throws -> URLRequest {
        let url = try LLMHTTPTransport.endpointURL(
            base: base ?? baseURL,
            path: v1Subpath,
            versionPrefix: "/v1"
        )
        let authHeader: (String, String)?
        if apiKey.isEmpty {
            authHeader = nil
        } else if provider.requestStyle.messagesAuth == .bearer {
            authHeader = ("Authorization", "Bearer \(apiKey)")
        } else {
            authHeader = ("x-api-key", apiKey)
        }
        return LLMHTTPTransport.makeRequest(
            url: url,
            body: body,
            accept: accept,
            attemptId: attemptId,
            authHeader: authHeader,
            extraHeaders: ["anthropic-version": Self.apiVersion]
        )
    }

    public func makeStreamRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            v1Subpath: "/messages",
            body: Self.requestBody(for: request, provider: provider, thinkingCache: thinkingCache),
            accept: "text/event-stream",
            attemptId: request.attemptId
        )
    }

    public func makeCompleteRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            v1Subpath: "/messages",
            body: Self.requestBody(for: request, provider: provider, thinkingCache: thinkingCache),
            attemptId: request.attemptId
        )
    }

    public func makeModelsRequest() throws -> URLRequest {
        if provider.kind == .deepseek {
            var deepSeekBase = provider.modelsBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while deepSeekBase.hasSuffix("/") { deepSeekBase.removeLast() }
            if deepSeekBase.lowercased().hasSuffix("/anthropic") {
                deepSeekBase = String(deepSeekBase.dropLast("/anthropic".count))
            }
            let url = try LLMHTTPTransport.endpointURL(base: deepSeekBase, path: "/models")
            return LLMHTTPTransport.makeRequest(
                url: url,
                body: nil,
                authHeader: apiKey.isEmpty ? nil : ("Authorization", "Bearer \(apiKey)")
            )
        }
        if provider.kind == .openAICompatible,
           let preset = provider.resolvedPreset,
           preset != .custom,
           preset != .miniMax,
           preset != .openDesign {
            let url = try LLMHTTPTransport.endpointURL(base: provider.modelsBaseURL, path: "/models")
            return LLMHTTPTransport.makeRequest(
                url: url,
                body: nil,
                authHeader: apiKey.isEmpty ? nil : ("Authorization", "Bearer \(apiKey)")
            )
        }
        return try makeRequest(
            v1Subpath: "/models",
            base: provider.modelsBaseURL,
            body: nil
        )
    }

    // MARK: - 请求体组装

    /// 将通用 `LLMRequest` 转换为 Anthropic `/v1/messages` 请求体。
    public static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting,
        thinkingCache: ModelThinkingCache = .shared
    ) -> Data {
        let systemText = LLMHTTPTransport.systemPromptText(for: request.messages)

        var chatMessages = encodeAnthropicMessages(from: request.messages)
        var mappedTools = encodeTools(from: request.tools)
        let cacheControl = Self.cacheControl(for: request, provider: provider)
        let cacheThreshold = Self.minimumCacheTokens
        let systemTokens = systemText.isEmpty ? 0 : TokenEstimator.estimate(systemText)
        let toolsTokens = estimateToolsTokens(mappedTools)

        // Anthropic 默认不自动缓存；system 达到 512 tokens 门槛时显式挂 ephemeral 断点。
        let system: AnthropicSystemContent?
        if systemText.isEmpty {
            system = nil
        } else if systemTokens >= cacheThreshold {
            system = .blocks([
                AnthropicTextBlock(
                    type: "text",
                    text: systemText,
                    cache_control: cacheControl
                ),
            ])
        } else {
            system = .text(systemText)
        }

        if !mappedTools.isEmpty, (systemTokens + toolsTokens) >= cacheThreshold {
            mappedTools[mappedTools.count - 1].cache_control = cacheControl
        }

        // 第二缓存断点挂在动态尾部工作区之前最后一条稳定的 assistant 历史消息上：
        // 若尾部存在断流续写三元组，跳过整个三元组，避免把缓存断点错挂在动态工作区之后。
        let stableSearchEnd = stableHistorySearchEnd(
            for: chatMessages,
            hasContinuationTailTuple: request.hasContinuationTailTuple
        )
        if stableSearchEnd > 0,
           let breakpointIdx = chatMessages[..<stableSearchEnd].lastIndex(where: { $0.role == "assistant" }) {
            let historyPrefixTokens = chatMessages[...breakpointIdx].reduce(0) { sum, message in
                sum + estimateMessageContentTokens(message.content)
            }
            if (systemTokens + toolsTokens + historyPrefixTokens) >= cacheThreshold {
                chatMessages[breakpointIdx].content = attachCacheControl(
                    cacheControl,
                    to: chatMessages[breakpointIdx].content
                )
            }
        }

        // Anthropic 不允许在强制 tool_choice 时开启 thinking。
        let resolved = request.resolveThinking(for: provider, thinkingCache: thinkingCache)
        var thinking: AnthropicThinking?
        var effort: String?
        if resolved.isEnabled {
            switch resolved.wireFormat {
            case .anthropicAdaptive:
                thinking = AnthropicThinking(type: "adaptive")
                effort = resolved.wireEffort
            case .anthropicEffortOnly:
                effort = resolved.wireEffort
            case .anthropicEnabledToggle:
                thinking = AnthropicThinking(type: "enabled")
            default:
                break
            }
        }
        let outputFormat: AnthropicOutputFormat?
        switch request.responseFormat {
        case .jsonSchema(_, let schema, _):
            outputFormat = AnthropicOutputFormat(type: "json_schema", schema: schema)
        case .jsonObject, .text, .none:
            // Anthropic Messages API output_config.format 仅支持 json_schema，不支持 json_object。
            outputFormat = nil
        }
        let outputConfig: AnthropicOutputConfig? = (effort != nil || outputFormat != nil)
            ? AnthropicOutputConfig(effort: effort, format: outputFormat)
            : nil

        // anthropic-version 2026-10-21 不包含 temperature / top_p / top_k 请求字段。
        let body = AnthropicRequestBody(
            model: request.model,
            max_tokens: max(1, request.maxTokens),
            messages: chatMessages,
            stream: request.stream,
            system: system,
            tools: mappedTools.isEmpty ? nil : mappedTools,
            tool_choice: mappedTools.isEmpty ? nil : makeToolChoice(for: request),
            thinking: thinking,
            output_config: outputConfig
        )
        return LLMWireJSON.encode(body)
    }

    private static func stableHistorySearchEnd(
        for chatMessages: [AnthropicMessage],
        hasContinuationTailTuple: Bool
    ) -> Int {
        guard !chatMessages.isEmpty else { return 0 }
        var end = chatMessages.count - 1
        while end > 0, isToolRoundMessage(chatMessages[end]) {
            end -= 1
        }
        if hasContinuationTailTuple, end >= 3 {
            end -= 3
        }
        return max(0, end)
    }

    private static func isToolRoundMessage(_ message: AnthropicMessage) -> Bool {
        guard case .blocks(let blocks) = message.content else { return false }
        return blocks.contains { block in
            switch block {
            case .toolUse, .toolResult:
                return true
            case .text, .thinking:
                return false
            }
        }
    }

    private static func attachCacheControl(
        _ cacheControl: AnthropicCacheControl,
        to content: AnthropicMessageContent
    ) -> AnthropicMessageContent {
        switch content {
        case .text(let text):
            return .blocks([.text(text: text, cacheControl: cacheControl)])
        case .blocks(var blocks):
            guard !blocks.isEmpty else { return content }
            blocks[blocks.count - 1] = blocks[blocks.count - 1].attachingCacheControl(cacheControl)
            return .blocks(blocks)
        }
    }

    private static func makeToolChoice(for request: LLMRequest) -> AnthropicToolChoice? {
        if let toolChoiceName = request.toolChoiceName, !toolChoiceName.isEmpty {
            return AnthropicToolChoice(
                type: "tool",
                name: toolChoiceName,
                disable_parallel_tool_use: request.parallelToolCalls == false ? true : nil
            )
        }
        if request.parallelToolCalls == false {
            return AnthropicToolChoice(
                type: "auto",
                name: nil,
                disable_parallel_tool_use: true
            )
        }
        return nil
    }

    // MARK: - 流式编解码

    fileprivate struct PendingToolCall {
        var id: String
        var name: String
        var json: String
    }

    public struct StreamState {
        fileprivate var pendingToolCalls: [Int: PendingToolCall] = [:]
        fileprivate var lastToolBlockIndex: Int?
        fileprivate let decoder = JSONDecoder()
    }

    public func makeStreamState() -> StreamState {
        StreamState()
    }

    public func finalizedToolCalls(state: StreamState) -> [LLMToolCall] {
        state.pendingToolCalls.keys.sorted().compactMap { idx in
            guard let item = state.pendingToolCalls[idx], !item.name.isEmpty else { return nil }
            let trimmed = item.json.trimmingCharacters(in: .whitespacesAndNewlines)
            return LLMToolCall(
                id: item.id,
                functionName: item.name,
                arguments: trimmed.isEmpty ? "{}" : item.json
            )
        }
    }

    public func consumeStreamPayload(
        _ payload: Data,
        event: String?,
        state: inout StreamState,
        collector: inout LLMStreamCollector,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws -> Bool {
        guard let decoded = try? state.decoder.decode(StreamEvent.self, from: payload) else {
            return false
        }
        try handleStreamEvent(
            decoded,
            eventName: event,
            collector: &collector,
            state: &state,
            continuation: continuation
        )
        return true
    }

    private func handleStreamEvent(
        _ event: StreamEvent,
        eventName: String?,
        collector: inout LLMStreamCollector,
        state: inout StreamState,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        if let error = event.error {
            throw LLMError.streamError(detail: error.detail)
        }
        if let usage = event.message?.usage ?? event.usage {
            let promptSum = (usage.input_tokens ?? 0)
                + (usage.cache_creation_input_tokens ?? 0)
                + (usage.cache_read_input_tokens ?? 0)
            collector.noteUsage(
                prompt: promptSum > 0 ? promptSum : nil,
                completion: usage.output_tokens,
                cached: usage.cache_read_input_tokens,
                useMaxForPrompt: true,
                useMaxForCompletion: true
            )
        }
        switch event.type ?? eventName ?? "" {
        case "content_block_start":
            guard event.content_block?.type == "tool_use" else { return }
            let idx = event.index ?? state.pendingToolCalls.count
            let id = event.content_block?.id ?? UUID().uuidString
            let name = event.content_block?.name ?? ""
            state.pendingToolCalls[idx] = PendingToolCall(id: id, name: name, json: "")
            state.lastToolBlockIndex = idx
            collector.noteEmitted()
        case "content_block_delta":
            if let thinking = event.delta?.thinking {
                collector.emitReasoning(thinking, continuation: continuation)
            }
            if let signature = event.delta?.signature {
                collector.emitReasoningSignature(signature, continuation: continuation)
            }
            if let text = event.delta?.text {
                collector.emitProse(text, continuation: continuation)
            }
            if let partial = event.delta?.partial_json, !partial.isEmpty {
                let idx = event.index ?? state.lastToolBlockIndex ?? 0
                if var current = state.pendingToolCalls[idx] {
                    current.json += partial
                    state.pendingToolCalls[idx] = current
                }
                collector.noteEmitted()
            }
        case "message_delta":
            if let reason = LLMHTTPTransport.normalizedFinishReason(event.delta?.stop_reason) {
                collector.finishReason = reason
            }
        case "message_stop":
            collector.sawDone = true
        default:
            break
        }
    }

    // MARK: - 非流式解码

    public func decodeCompletion(from data: Data) throws -> LLMCompletionPayload {
        let decoded = try LLMHTTPTransport.decode(MessageResponse.self, from: data)
        if let error = decoded.error {
            throw LLMError.streamError(detail: error.detail)
        }
        let content = decoded.content ?? []
        let outputText = content
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
        let reasoningText = content
            .filter { $0.type == "thinking" }
            .compactMap { $0.thinking ?? $0.text }
            .joined()
        let toolCalls: [LLMToolCall] = content.compactMap { block in
            guard block.type == "tool_use", let name = block.name else { return nil }
            let args = block.input?.jsonString() ?? "{}"
            return LLMToolCall(id: block.id ?? "", functionName: name, arguments: args)
        }
        let usage = decoded.usage
        let promptTokens = (usage?.input_tokens ?? 0)
            + (usage?.cache_creation_input_tokens ?? 0)
            + (usage?.cache_read_input_tokens ?? 0)
        let completionTokens = usage?.output_tokens ?? 0
        return LLMCompletionPayload(
            text: outputText,
            reasoning: reasoningText,
            toolCalls: toolCalls,
            finishReason: LLMHTTPTransport.normalizedFinishReason(decoded.stop_reason),
            promptTokens: promptTokens > 0 ? promptTokens : nil,
            completionTokens: completionTokens > 0 ? completionTokens : nil,
            totalTokens: nil,
            cachedTokens: usage?.cache_read_input_tokens
        )
    }

    public func decodeModels(from data: Data) throws -> ExtractedModelList {
        try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: data)
    }

    public func shouldRetryWithoutThinking(status: Int, body: String) -> Bool {
        Self.isUnsupportedThinking(status: status, body: body)
    }
}
