import CoreContextKit
import CoreModelKit
import Foundation

/// OpenAI 兼容协议的客户端。DeepSeek、OpenRouter、以及任何自建网关都走这一份。
///
/// 端点：`{base}/chat/completions`、`{base}/models`。
/// 鉴权：`Authorization: Bearer <key>`。
/// 流式：SSE，每行 `data: {...}`，结尾 `data: [DONE]`。
final class OpenAICompatibleClient: LLMClient {
    private let baseURL: String
    private let apiKey: String
    private let provider: ProviderSetting
    private let onUsage: (@Sendable (LLMUsageRecord) -> Void)?

    /// 全应用共享一条 URLSession。
    ///
    /// 复用连接池与 TLS 会话缓存，避免每次请求新建 session 持有多余连接。
    ///
    /// - `ephemeral` 且 `urlCache = nil`：LLM 响应不应写入 URL 缓存，SSE 流式数据亦同。
    /// - `waitsForConnectivity = false`：交互式请求遇网络断开立即返回错误，避免长时间挂起。
    static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // 流式响应可能长时间无增量数据，设置充足的请求超时；资源超时用于防范连接异常挂起。
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 900
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()

    private var session: URLSession { Self.sharedSession }

    init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.provider = provider
        self.onUsage = onUsage
    }

    // MARK: - URL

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

    static func requestBody(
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

    // MARK: - 流式

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        LLMHTTPTransport.makeStream { continuation in
            await self.runStream(request, continuation: continuation)
        }
    }

    private func runStream(
        _ request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async {
        await LLMHTTPTransport.runStream(continuation: continuation) {
            var req = request
            req.stream = true
            let baseAttemptId = req.attemptId
            var (bytes, http) = try await openStream(for: req)

            // 最多按顺序回退三次：剥离不支持的 stream_options、tools 或思考参数，并更新幂等键避免网关重放首次 4xx。
            for attempt in 1...3 where (400..<500).contains(http.statusCode) {
                let body = try await LLMHTTPTransport.drain(bytes)
                if provider.requestStyle.sendsStreamOptions,
                   req.sendStreamOptions,
                   Self.isUnsupportedStreamOptions(status: http.statusCode, body: body) {
                    req.sendStreamOptions = false
                    req.attemptId = baseAttemptId.map { "\($0)-retry\(attempt)" }
                    (bytes, http) = try await openStream(for: req)
                    continue
                }
                if !(req.tools?.isEmpty ?? true),
                   Self.isUnsupportedTools(status: http.statusCode, body: body) {
                    req.tools = nil
                    req.toolChoiceName = nil
                    req.parallelToolCalls = nil
                    req.attemptId = baseAttemptId.map { "\($0)-retry\(attempt)" }
                    (bytes, http) = try await openStream(for: req)
                    continue
                }
                if !req.omitThinking,
                   !req.forceThinkingDisabledLiteral,
                   Self.isUnsupportedReasoning(status: http.statusCode, body: body) {
                    req.omitThinking = true
                    req.attemptId = (baseAttemptId ?? req.attemptId ?? UUID().uuidString) + "-omit-thinking"
                    (bytes, http) = try await openStream(for: req)
                    continue
                }
                throw LLMError.http(status: http.statusCode, body: body)
            }

            guard (200..<300).contains(http.statusCode) else {
                let body = try await LLMHTTPTransport.drain(bytes)
                throw LLMError.http(status: http.statusCode, body: body)
            }
            try await consumeStream(
                bytes,
                request: req,
                startsInsideThink: false,
                continuation: continuation
            )
        }
    }

    private func openStream(for req: LLMRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let urlRequest = try makeRequest(
            path: "/chat/completions",
            body: Self.requestBody(for: req, provider: provider),
            accept: "text/event-stream",
            attemptId: req.attemptId
        )
        return try await LLMHTTPTransport.openRawBytes(urlRequest, session: session)
    }

    private static func isUnsupportedStreamOptions(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        guard lower.contains("stream_options") else { return false }
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "not allowed", "not permitted", "extra fields", "invalid",
            "不支持", "不允许",
        ]
        return markers.contains { lower.contains($0) }
    }

    static func isUnsupportedTools(status: Int, body: String) -> Bool {
        guard status == 400 || status == 422 else { return false }
        let lower = body.lowercased()
        let mentionsTools = lower.contains("tool") || lower.contains("function")
        guard mentionsTools else { return false }
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "not allowed", "not permitted", "invalid", "disabled",
            "不支持", "不允许",
        ]
        return markers.contains { lower.contains($0) }
    }

    static func isUnsupportedReasoning(status: Int, body: String) -> Bool {
        guard (400..<500).contains(status) else { return false }
        let lower = body.lowercased()
        let mandatoryPhrases = [
            "reasoning is mandatory",
            "reasoning cannot be disabled",
            "reasoning can not be disabled",
            "reasoning cannot be turned off",
            "reasoning must be enabled",
            "cannot disable reasoning",
            "不能禁用推理", "推理不可关闭", "推理不能关闭", "推理为必选项", "必须开启推理",
        ]
        if mandatoryPhrases.contains(where: { lower.contains($0) }) {
            return true
        }
        let fields = ["reasoning", "effort", "thinking", "enable_thinking"]
        let markers = [
            "unsupported", "not supported", "unknown", "unrecognized",
            "invalid", "不支持", "未知",
        ]
        return markers.contains { lower.contains($0) }
            && fields.contains { lower.contains($0) }
    }

    private struct ToolCallAccumulator {
        private var pending: [Int: (id: String, name: String, arguments: String)] = [:]
        private var maxIndex = -1

        mutating func append(_ deltas: [StreamChunk.Choice.Delta.ToolCallDelta]) {
            for tc in deltas {
                let isArgumentsOnly = (tc.id?.isEmpty ?? true) && (tc.function?.name?.isEmpty ?? true)
                let idx: Int
                if let explicit = tc.index {
                    idx = explicit
                } else if isArgumentsOnly, maxIndex >= 0 {
                    idx = maxIndex
                } else {
                    idx = maxIndex + 1
                }
                maxIndex = max(maxIndex, idx)
                var current = pending[idx] ?? (id: "", name: "", arguments: "")
                if let id = tc.id, !id.isEmpty { current.id = id }
                if let name = tc.function?.name, !name.isEmpty { current.name = name }
                if let args = tc.function?.arguments, !args.isEmpty { current.arguments += args }
                pending[idx] = current
            }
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

    private func consumeStream(
        _ bytes: URLSession.AsyncBytes,
        request: LLMRequest,
        startsInsideThink: Bool,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var collector = LLMStreamCollector(startsInsideThink: startsInsideThink)
        var toolCalls = ToolCallAccumulator()
        defer {
            collector.reportUsageIfNeeded(
                providerKind: provider.kind.rawValue,
                request: request,
                onUsage: onUsage
            )
        }
        // 单条数据流复用同一个解码器实例，避免为每个 chunk 重复创建 JSONDecoder。
        let chunkDecoder = JSONDecoder()

        for try await line in bytes.lines {
            if Task.isCancelled {
                continuation.finish(throwing: LLMError.cancelled)
                return
            }
            collector.recordRawLine(line)
            switch LLMHTTPTransport.parseSSELine(line) {
            case .ignore:
                continue
            case .done:
                collector.sawDone = true
                break
            case .payload(let payload):
                guard let data = payload.data(using: .utf8) else { continue }
                // 在长时间流式处理中限制临时对象的作用域，及时释放单行内存。
                guard let chunk = autoreleasepool(invoking: {
                    try? chunkDecoder.decode(StreamChunk.self, from: data)
                }) else {
                    collector.noteUndecodableLine()
                    continue
                }
                try handleChunk(
                    chunk,
                    collector: &collector,
                    toolCalls: &toolCalls,
                    continuation: continuation
                )
            }
            if collector.sawDone { break }
        }

        try collector.finishStream(
            continuation: continuation,
            pendingToolCalls: toolCalls.finalizedCalls()
        )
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
               !rawReason.isEmpty {
                collector.finishReason = rawReason
            }
            let delta = choice.delta
            if let reasoning = delta?.reasoningText ?? chunk.reasoningText {
                collector.emitReasoning(reasoning, continuation: continuation)
            }
            if let toolDeltas = delta?.tool_calls, !toolDeltas.isEmpty {
                collector.noteEmitted()
                toolCalls.append(toolDeltas)
            }
            if let content = delta?.contentText ?? chunk.contentText {
                collector.emitProse(content, continuation: continuation)
            }
            return
        }

        if collector.finishReason == nil {
            collector.finishReason = chunk.stop_reason
        }
        if let content = chunk.contentText, !content.isEmpty {
            collector.emitProse(content, continuation: continuation)
        } else if let reasoning = chunk.reasoningText {
            collector.emitReasoning(reasoning, continuation: continuation)
        }
    }

    /// 错误信息中回显原始响应的长度上限，确保足以识别错误分类。
    private static func clip(_ text: String) -> String {
        let limit = 600
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }

    // MARK: - 一次性

    /// 发送单次请求并统一处理 HTTP 状态：规范化取消异常，非 2xx 附带原始响应。
    /// 供单次补全、连通性探测及模型列表查询复用，统一状态码判定逻辑。
    private func send(_ urlRequest: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await LLMHTTPTransport.performData(urlRequest, session: session)
    }

    /// `/chat/completions` 的非流式响应。返回解码结果和原文，正文/思考的判断留给调用方。
    private func completionPayload(_ request: LLMRequest) async throws -> (CompletionResponse, String) {
        var req = request
        req.stream = false
        var retriedTools = false
        var retriedReasoning = false
        var data = Data()
        while true {
            let urlRequest = try makeRequest(
                path: "/chat/completions",
                body: Self.requestBody(for: req, provider: provider),
                attemptId: req.attemptId
            )
            do {
                (data, _) = try await send(urlRequest)
                break
            } catch let LLMError.http(status, body) {
                if !retriedTools,
                   !(req.tools?.isEmpty ?? true),
                   Self.isUnsupportedTools(status: status, body: body) {
                    retriedTools = true
                    req.tools = nil
                    req.toolChoiceName = nil
                    req.parallelToolCalls = nil
                    req.attemptId = req.attemptId.map { "\($0)-retry1" }
                    continue
                }
                if !retriedReasoning,
                   !req.omitThinking,
                   !req.forceThinkingDisabledLiteral,
                   Self.isUnsupportedReasoning(status: status, body: body) {
                    retriedReasoning = true
                    req.omitThinking = true
                    req.attemptId = (req.attemptId ?? UUID().uuidString) + "-omit-thinking"
                    continue
                }
                throw LLMError.http(status: status, body: body)
            }
        }
        let raw = String(data: data, encoding: .utf8) ?? ""
        guard let decoded = try? JSONDecoder().decode(CompletionResponse.self, from: data) else {
            throw LLMError.emptyResponse(detail: Self.clip(raw))
        }
        if let streamError = decoded.error {
            throw LLMError.streamError(detail: streamError.detail)
        }
        let usage = decoded.usage ?? decoded.response?.usage
        let message = decoded.choices?.first?.message
        let outputText = message?.content ?? message?.text ?? message?.output_text ?? ""
        let reasoningText = [
            message?.reasoning_content,
            message?.reasoning,
            message?.analysis,
            message?.thinking,
            message?.thought,
        ].compactMap { $0 }.first ?? ""
        let toolCalls: [LLMToolCall] = (message?.tool_calls ?? []).compactMap { tc in
            guard let name = tc.function?.name, !name.isEmpty else { return nil }
            return LLMToolCall(
                id: tc.id ?? "",
                functionName: name,
                arguments: tc.function?.arguments ?? "{}"
            )
        }
        let hasPayload = !outputText.isEmpty
            || !reasoningText.isEmpty
            || !toolCalls.isEmpty
            || (usage?.resolvedTotalTokens ?? 0) > 0
            || (usage?.resolvedPromptTokens ?? 0) > 0
            || (usage?.resolvedCompletionTokens ?? 0) > 0
        LLMTokenUsage.recordAndReport(
            providerKind: provider.kind.rawValue,
            reportedPrompt: usage?.resolvedPromptTokens,
            reportedCompletion: usage?.resolvedCompletionTokens,
            reportedTotal: usage?.resolvedTotalTokens,
            reportedCached: usage?.resolvedCachedTokens,
            request: req,
            outputText: outputText,
            reasoningText: reasoningText,
            toolCalls: toolCalls,
            emittedAnything: hasPayload,
            onUsage: onUsage
        )
        return (decoded, raw)
    }

    func complete(_ request: LLMRequest) async throws -> String {
        let (decoded, raw) = try await completionPayload(request)
        let choice = decoded.choices?.first
        if request.failOnLength,
           choice?.finish_reason?.lowercased() == "length" {
            throw LLMError.truncated(detail: "finish_reason=length")
        }
        let message = choice?.message
        let rawText = message?.content ?? message?.text ?? message?.output_text ?? ""
        let split = ThinkTagStreamSplitter.stripThinkTags(
            from: rawText,
            startsInsideThink: false
        )
        let text = split.prose
        if text.isEmpty {
            // 推理型模型可能仅返回 reasoning_content 或未闭合的 <think>。
            let reasoning = message?.reasoning_content
                ?? message?.reasoning
                ?? message?.analysis
                ?? message?.thinking
                ?? message?.thought
                ?? split.reasoning
            if !reasoning.isEmpty {
                throw LLMError.emptyResponse(
                    detail: "仅返回思考内容（\(reasoning.count) 字），正文为空；通常由 thinking / max_tokens 配置所致。"
                )
            }
            throw LLMError.emptyResponse(detail: Self.clip(raw))
        }
        return text
    }

    // MARK: - 模型列表

    func listModels() async throws -> [String] {
        let (data, _) = try await send(
            try makeRequest(path: "/models", base: provider.modelsBaseURL, body: nil)
        )
        return try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: data, providerID: provider.id)
    }

    // MARK: - 连通性

    func testConnection() async throws {
        let model = provider.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.isEmpty {
            _ = try await listModels()
            return
        }
        // 探测请求仅验证服务地址、API Key 及模型有效性；推理型模型只返回 reasoning 也视为连通。
        let probe = LLMRequest(
            model: model,
            messages: [.user("你好")],
            stream: false,
            temperature: 0.2,
            maxTokens: 64
        )
        _ = try await probeOnly(probe)
    }

    /// HTTP 200 且能解成 completion 即连通；只有 reasoning_content 也算正常。
    private func probeOnly(_ request: LLMRequest) async throws -> String {
        let (decoded, raw) = try await completionPayload(request)
        guard let choice = decoded.choices?.first else {
            throw LLMError.emptyResponse(detail: Self.clip(raw))
        }
        // 包含正文内容或思考过程之一，即表明该请求链路联通正常。
        let message = choice.message
        let text = message?.content
            ?? message?.text
            ?? message?.output_text
            ?? ""
        if !text.isEmpty { return text }
        let reasoning = message?.reasoning_content
            ?? message?.reasoning
            ?? message?.analysis
            ?? message?.thinking
            ?? message?.thought
            ?? ""
        if !reasoning.isEmpty { return reasoning }
        throw LLMError.emptyResponse(detail: Self.clip(raw))
    }

    // MARK: - 辅助

    /// 自检用：从一行 SSE JSON 里取错误详情，验证错误块不会被静默丢掉。
    static func streamErrorDetail(from data: Data) -> String? {
        (try? JSONDecoder().decode(StreamChunk.self, from: data))?.error?.detail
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
        var reasoning_effort: String? = nil
        var reasoning: ChatReasoning? = nil
        var thinking: ChatThinking? = nil
        var enable_thinking: Bool? = nil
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

                var reasoningText: String? {
                    [reasoning_content, reasoning, analysis, thinking, thought]
                        .compactMap { $0 }
                        .first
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

        var reasoningText: String? {
            [reasoning_content, reasoning, analysis, thinking, thought]
                .compactMap { $0 }
                .first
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
