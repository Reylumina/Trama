import CoreContextKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// OpenAI 兼容协议的纯编解码器。DeepSeek、OpenRouter 与自建网关都复用这一份。
///
/// 端点：`{base}/chat/completions`、`{base}/models`。
/// 鉴权：`Authorization: Bearer <key>`。
public struct OpenAICompatibleClient: LLMWireCodec {
    private let baseURL: String
    private let apiKey: String
    public let provider: ProviderSetting

    public var supportsStreamOptionsFallback: Bool { true }
    public var supportsToolsFallback: Bool { true }
    public var emptyResponseDetail: String { "OpenAI 兼容端点未返回任何文本内容" }

    public init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.provider = provider
    }

    // MARK: - URL 与请求

    private func makeRequest(
        path: String,
        base: String? = nil,
        body: Data?,
        accept: String = "application/json",
        attemptId: String? = nil
    ) throws -> URLRequest {
        let url = try LLMHTTPTransport.endpointURL(base: base ?? baseURL, path: path)
        return LLMHTTPTransport.makeRequest(
            url: url,
            body: body,
            accept: accept,
            attemptId: attemptId,
            authHeader: apiKey.isEmpty ? nil : ("Authorization", "Bearer \(apiKey)"),
            provider: provider
        )
    }

    public func makeStreamRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            path: "/chat/completions",
            body: Self.requestBody(for: request, provider: provider),
            accept: "text/event-stream",
            attemptId: request.attemptId
        )
    }

    public func makeCompleteRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            path: "/chat/completions",
            body: Self.requestBody(for: request, provider: provider),
            attemptId: request.attemptId
        )
    }

    public func makeModelsRequest() throws -> URLRequest {
        try makeRequest(
            path: "/models",
            base: provider.modelsBaseURL,
            body: nil
        )
    }

    // MARK: - 请求体组装

    /// 推理方言：统一封装不同服务商/模型对 `reasoning_content` 字段的差异。
    private enum ReasoningDialect {
        case deepseek
        case kimi
        case glm
        case standard

        init(isDeepSeek: Bool, model: String) {
            if isDeepSeek {
                self = .deepseek
                return
            }
            let lower = model.lowercased()
            if lower.contains("deepseek") {
                self = .deepseek
            } else if lower.contains("kimi") || lower.contains("moonshot") {
                self = .kimi
            } else if lower.contains("glm") {
                self = .glm
            } else {
                self = .standard
            }
        }

        var supportsReasoningContent: Bool { self != .standard }
    }

    public static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting
    ) -> Data {
        let style = provider.requestStyle
        let resolved = request.resolveThinking(for: provider)
        let dialect = ReasoningDialect(isDeepSeek: style.isDeepSeek, model: request.model)

        var body = ChatCompletionsBody(
            model: request.model,
            messages: request.messages.map { encodeMessage($0, dialect: dialect) },
            stream: request.stream,
            max_tokens: request.maxTokens
        )
        if request.stream, request.sendStreamOptions, style.sendsStreamOptions {
            body.stream_options = StreamOptions(include_usage: true)
        }
        applyThinkingConfig(to: &body, request: request, resolved: resolved)
        if let format = request.responseFormat {
            body.response_format = encodeResponseFormat(format)
        }

        let mappedTools: [ChatTool] = (request.tools ?? []).compactMap { tool in
            guard let parameters = JSONValue.parse(tool.parametersJSON) else { return nil }
            return ChatTool(
                type: "function",
                function: ChatFunctionDefinition(
                    name: tool.name,
                    description: tool.description,
                    parameters: parameters
                )
            )
        }
        if !mappedTools.isEmpty {
            body.tools = mappedTools
            if let toolChoiceName = request.toolChoiceName, !toolChoiceName.isEmpty {
                body.tool_choice = ChatToolChoice(
                    type: "function",
                    function: ChatToolChoiceFunction(name: toolChoiceName)
                )
            }
            body.parallel_tool_calls = request.parallelToolCalls
        }
        return LLMWireJSON.encode(body)
    }

    private static func encodeResponseFormat(_ format: LLMResponseFormat) -> ChatResponseFormat {
        switch format {
        case .text:
            return ChatResponseFormat(type: "text")
        case .jsonObject:
            return ChatResponseFormat(type: "json_object")
        case .jsonSchema(let name, let schema, let strict):
            return ChatResponseFormat(
                type: "json_schema",
                json_schema: ChatResponseFormatSchema(name: name, schema: schema, strict: strict)
            )
        }
    }

    private static func encodeMessage(
        _ message: LLMMessage,
        dialect: ReasoningDialect
    ) -> ChatMessage {
        if message.role == .tool {
            let callID = message.toolCallID.flatMap { $0.isEmpty ? nil : $0 }
            return ChatMessage(role: .tool, content: message.content, tool_call_id: callID)
        }
        guard message.role == .assistant else {
            return ChatMessage(role: message.role, content: message.content)
        }
        let reasoning: String? = dialect.supportsReasoningContent
            ? message.reasoningContent.flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let toolCalls: [ChatToolCall]? = message.toolCalls?.isEmpty == false
            ? message.toolCalls?.map { call in
                ChatToolCall(
                    id: call.id,
                    type: "function",
                    function: ChatToolCallFunction(
                        name: call.functionName,
                        arguments: call.arguments
                    )
                )
            }
            : nil
        return ChatMessage(
            role: .assistant,
            content: message.content,
            reasoning_content: reasoning,
            tool_calls: toolCalls
        )
    }

    private static func applyThinkingConfig(
        to body: inout ChatCompletionsBody,
        request: LLMRequest,
        resolved: ResolvedThinking
    ) {
        if resolved.forceThinkingDisabledLiteral {
            body.thinking = ChatThinking(type: "disabled")
            body.temperature = request.temperature
            return
        }
        if resolved.omitThinking {
            body.temperature = request.temperature
            return
        }
        if resolved.shouldSendTemperature {
            body.temperature = request.temperature
        }
        let effort = resolved.wireEffort
        switch resolved.wireFormat {
        case .none:
            break
        case .openAIChatEffort(let emitNoneWhenOff):
            if resolved.isEnabled || emitNoneWhenOff {
                body.reasoning_effort = effort
            }
        case .openRouterReasoning:
            body.reasoning = resolved.isEnabled
                ? ChatReasoning(effort: effort, enabled: nil)
                : ChatReasoning(effort: nil, enabled: false)
        case .deepSeekChat:
            if resolved.isEnabled {
                body.thinking = ChatThinking(type: "enabled")
                body.reasoning_effort = effort
            } else {
                body.thinking = ChatThinking(type: "disabled")
            }
        case .glmChat:
            body.thinking = ChatThinking(type: "enabled")
            body.reasoning_effort = effort
        case .kimiChat:
            body.reasoning_effort = effort
        case .qwenChat:
            if resolved.isEnabled {
                body.enable_thinking = true
                body.reasoning_effort = effort
            } else {
                body.enable_thinking = false
            }
        case .hunyuanChat:
            body.reasoning_effort = resolved.isEnabled ? effort : "no_think"
        case .openAIResponses, .anthropicAdaptive, .anthropicEffortOnly,
             .anthropicEnabledToggle, .geminiThinkingConfig:
            break
        }
    }

    // MARK: - 流式编解码

    public struct StreamState {
        fileprivate var toolCalls = ToolCallAccumulator()
    }

    public func makeStreamState() -> StreamState {
        StreamState()
    }

    public func finalizedToolCalls(state: StreamState) -> [LLMToolCall] {
        state.toolCalls.finalizedCalls()
    }

    public func consumeStreamPayload(
        _ payload: Data,
        event: String?,
        state: inout StreamState,
        collector: inout LLMStreamCollector,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws -> Bool {
        guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: payload) else {
            return false
        }
        try handleChunk(
            chunk,
            collector: &collector,
            toolCalls: &state.toolCalls,
            continuation: continuation
        )
        return true
    }

    fileprivate struct ToolCallAccumulator {
        private struct Pending {
            var id: String
            var name: String
            var arguments: String
        }

        private var pending: [Int: Pending] = [:]
        private var maxIndex = -1

        mutating func append(index: Int?, id: String?, name: String?, arguments: String?) {
            let isArgumentsOnly = (id?.isEmpty ?? true) && (name?.isEmpty ?? true)
            let idx: Int
            if let explicit = index {
                idx = explicit
            } else if isArgumentsOnly, maxIndex >= 0 {
                idx = maxIndex
            } else {
                idx = maxIndex + 1
            }
            maxIndex = max(maxIndex, idx)
            var current = pending[idx] ?? Pending(id: "", name: "", arguments: "")
            if let id, !id.isEmpty { current.id = id }
            if let name, !name.isEmpty { current.name = name }
            if let arguments, !arguments.isEmpty { current.arguments += arguments }
            pending[idx] = current
        }

        func finalizedCalls() -> [LLMToolCall] {
            pending.keys.sorted().compactMap { idx in
                guard let builder = pending[idx] else { return nil }
                let cleanName = builder.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanName.isEmpty else { return nil }
                let callID = builder.id.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawArgs = builder.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                return LLMToolCall(
                    id: callID.isEmpty ? UUID().uuidString : callID,
                    functionName: cleanName,
                    arguments: rawArgs.isEmpty ? "{}" : builder.arguments
                )
            }
        }
    }

    private func handleChunk(
        _ chunk: StreamChunk,
        collector: inout LLMStreamCollector,
        toolCalls: inout ToolCallAccumulator,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        // 状态码 200 的流式响应中亦可能下发错误信息，须捕获防止不完整正文被误判为正常结束。
        if let streamError = chunk.error {
            throw LLMError.streamError(detail: streamError.detail)
        }

        if let usage = chunk.usage ?? chunk.response?.usage {
            collector.noteUsage(
                prompt: usage.resolvedPromptTokens,
                completion: usage.resolvedCompletionTokens,
                total: usage.resolvedTotalTokens,
                cached: usage.resolvedCachedTokens
            )
        }

        if let choice = chunk.choices?.first {
            if collector.finishReason == nil,
               let rawReason = choice.finish_reason ?? choice.delta?.stop_reason ?? chunk.stop_reason,
               let reason = Self.normalizedFinishReason(rawReason) {
                collector.finishReason = reason
            }
            let delta = choice.delta
            if let reasoning = Self.firstReasoning(
                delta?.reasoning_content, delta?.reasoning, delta?.analysis,
                delta?.thinking, delta?.thought
            ) ?? Self.firstReasoning(
                chunk.reasoning_content, chunk.reasoning, chunk.analysis,
                chunk.thinking, chunk.thought
            ) {
                collector.emitReasoning(reasoning, continuation: continuation)
            }
            if let toolDeltas = delta?.tool_calls, !toolDeltas.isEmpty {
                collector.noteEmitted()
                for tc in toolDeltas {
                    toolCalls.append(
                        index: tc.index,
                        id: tc.id,
                        name: tc.function?.name,
                        arguments: tc.function?.arguments
                    )
                }
            }
            if let content = delta?.contentText ?? chunk.contentText, !content.isEmpty {
                collector.emitProse(content, continuation: continuation)
            }
            return
        }

        if collector.finishReason == nil,
           let reason = Self.normalizedFinishReason(chunk.stop_reason) {
            collector.finishReason = reason
        }
        if let content = chunk.contentText, !content.isEmpty {
            collector.emitProse(content, continuation: continuation)
        } else if let reasoning = Self.firstReasoning(
            chunk.reasoning_content, chunk.reasoning, chunk.analysis,
            chunk.thinking, chunk.thought
        ) {
            collector.emitReasoning(reasoning, continuation: continuation)
        }
    }

    // MARK: - 非流式解码

    public func decodeCompletion(from data: Data) throws -> LLMCompletionPayload {
        let raw = String(data: data, encoding: .utf8) ?? ""
        let decoded = try LLMHTTPTransport.decode(CompletionResponse.self, from: data)
        if let streamError = decoded.error {
            throw LLMError.streamError(detail: streamError.detail)
        }
        let usage = decoded.usage ?? decoded.response?.usage
        let message = decoded.choices?.first?.message
        let outputText = message?.content ?? message?.text ?? message?.output_text ?? ""
        let toolCalls: [LLMToolCall] = (message?.tool_calls ?? []).compactMap { tc in
            guard let name = tc.function?.name, !name.isEmpty else { return nil }
            return LLMToolCall(
                id: tc.id ?? "",
                functionName: name,
                arguments: tc.function?.arguments ?? "{}"
            )
        }
        return LLMCompletionPayload(
            text: outputText,
            reasoning: message?.reasoningText ?? "",
            toolCalls: toolCalls,
            finishReason: Self.normalizedFinishReason(decoded.choices?.first?.finish_reason),
            promptTokens: usage?.resolvedPromptTokens,
            completionTokens: usage?.resolvedCompletionTokens,
            totalTokens: usage?.resolvedTotalTokens,
            cachedTokens: usage?.resolvedCachedTokens,
            rawDetail: LLMHTTPTransport.clip(raw)
        )
    }

    public func decodeModels(from data: Data) throws -> [String] {
        try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: data,
            providerID: provider.id
        )
    }

    // MARK: - 4xx 判定与辅助

    public func shouldRetryWithoutThinking(status: Int, body: String) -> Bool {
        LLMHTTPTransport.isUnsupportedReasoning(status: status, body: body)
    }

    /// 自检用：从一行 SSE JSON 里取错误详情，验证错误块不会被静默丢掉。
    public static func streamErrorDetail(from data: Data) -> String? {
        (try? JSONDecoder().decode(StreamChunk.self, from: data))?.error?.detail
    }

    private static func firstReasoning(
        _ reasoningContent: String?,
        _ reasoning: String?,
        _ analysis: String?,
        _ thinking: String?,
        _ thought: String?
    ) -> String? {
        [reasoningContent, reasoning, analysis, thinking, thought]
            .compactMap { $0 }
            .first { !$0.isEmpty }
    }

    private static func normalizedFinishReason(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "length" || lower == "max_tokens" || lower == "max_output_tokens" {
            return "length"
        }
        return lower
    }

    // MARK: - 线格式

    private struct ChatCompletionsBody: Encodable {
        var model: String
        var messages: [ChatMessage]
        var stream: Bool
        var stream_options: StreamOptions? = nil
        var temperature: Double? = nil
        var max_tokens: Int
        var tools: [ChatTool]? = nil
        var tool_choice: ChatToolChoice? = nil
        var parallel_tool_calls: Bool? = nil
        var response_format: ChatResponseFormat? = nil
        var reasoning_effort: String? = nil
        var reasoning: ChatReasoning? = nil
        var thinking: ChatThinking? = nil
        var enable_thinking: Bool? = nil
    }

    private struct ChatResponseFormat: Encodable {
        var type: String
        var json_schema: ChatResponseFormatSchema? = nil
    }

    private struct ChatResponseFormatSchema: Encodable {
        var name: String
        var schema: JSONValue
        var strict: Bool
    }

    private struct StreamOptions: Encodable {
        var include_usage: Bool
    }

    private struct ChatMessage: Encodable {
        var role: LLMRole
        var content: String
        var tool_call_id: String? = nil
        var reasoning_content: String? = nil
        var tool_calls: [ChatToolCall]? = nil
    }

    private struct ChatToolCall: Encodable {
        var id: String
        var type: String
        var function: ChatToolCallFunction
    }

    private struct ChatToolCallFunction: Encodable {
        var name: String
        var arguments: String
    }

    private struct ChatTool: Encodable {
        var type: String
        var function: ChatFunctionDefinition
    }

    private struct ChatFunctionDefinition: Encodable {
        var name: String
        var description: String
        var parameters: JSONValue
    }

    private struct ChatToolChoice: Encodable {
        var type: String
        var function: ChatToolChoiceFunction
    }

    private struct ChatToolChoiceFunction: Encodable {
        var name: String
    }

    private struct ChatReasoning: Encodable {
        var effort: String?
        var enabled: Bool?
    }

    private struct ChatThinking: Encodable {
        var type: String
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCallDelta: Decodable {
                    struct FunctionDelta: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int?
                    let id: String?
                    let function: FunctionDelta?
                }

                let content: String?
                let text: String?
                let output_text: String?
                let reasoning_content: String?
                let reasoning: String?
                let analysis: String?
                let thinking: String?
                let thought: String?
                let stop_reason: String?
                let tool_calls: [ToolCallDelta]?

                var contentText: String? {
                    content ?? text ?? output_text
                }
            }
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let content: String?
        let text: String?
        let reasoning_content: String?
        let reasoning: String?
        let analysis: String?
        let thinking: String?
        let thought: String?
        let stop_reason: String?
        let usage: UsagePayload?
        let response: WrappedResponseUsage?
        let error: StreamError?

        var contentText: String? {
            content ?? text
        }
    }

    private struct UsagePayload: Decodable {
        struct PromptTokensDetails: Decodable {
            let cached_tokens: Int?
        }

        let prompt_tokens: Int?
        let completion_tokens: Int?
        let total_tokens: Int?
        let input_tokens: Int?
        let output_tokens: Int?
        let prompt_tokens_details: PromptTokensDetails?
        let prompt_cache_hit_tokens: Int?

        var resolvedPromptTokens: Int? { prompt_tokens ?? input_tokens }
        var resolvedCompletionTokens: Int? { completion_tokens ?? output_tokens }
        var resolvedCachedTokens: Int? { prompt_tokens_details?.cached_tokens ?? prompt_cache_hit_tokens }
        var resolvedTotalTokens: Int? {
            if let total_tokens, total_tokens > 0 { return total_tokens }
            let p = resolvedPromptTokens ?? 0
            let c = resolvedCompletionTokens ?? 0
            return (p + c) > 0 ? (p + c) : nil
        }
    }

    private struct WrappedResponseUsage: Decodable {
        let usage: UsagePayload?
    }

    /// 200 响应里也可能以 `{"error":{...}}` 返回限流、过滤等错误。
    private struct StreamError: Decodable {
        let message: String?
        let type: String?

        var detail: String {
            let text = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty {
                if let type, !type.isEmpty { return "\(type)：\(text)" }
                return text
            }
            return type ?? "服务端返回了错误"
        }
    }

    private struct CompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                struct ToolCall: Decodable {
                    struct Function: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let id: String?
                    let function: Function?
                }
                let content: String?
                let text: String?
                let output_text: String?
                let tool_calls: [ToolCall]?
                /// 思考型模型把推理过程放这里，`content` 可能为空。
                let reasoning_content: String?
                let reasoning: String?
                let analysis: String?
                let thinking: String?
                let thought: String?

                var reasoningText: String? {
                    OpenAICompatibleClient.firstReasoning(
                        reasoning_content,
                        reasoning,
                        analysis,
                        thinking,
                        thought
                    )
                }
            }
            let message: Message?
            let finish_reason: String?
        }
        let choices: [Choice]?
        let usage: UsagePayload?
        let response: WrappedResponseUsage?
        let error: StreamError?
    }
}
