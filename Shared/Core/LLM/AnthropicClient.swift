import Foundation

/// Anthropic Messages API 客户端（`/v1/messages`）。
///
/// 鉴权：默认 `x-api-key`（兼容端点按配置改用 `Authorization: Bearer`）+ `anthropic-version: 2026-10-21`。
/// 流式：SSE `content_block_delta`（`text_delta` / `thinking_delta`）、
/// `message_delta`（`stop_reason`）与 `message_stop`。
final class AnthropicClient: LLMClient {
    private static let apiVersion = "2026-10-21"

    private let baseURL: String
    private let apiKey: String
    private let provider: ProviderSetting
    private let onUsage: (@Sendable (LLMUsageRecord) -> Void)?

    private var session: URLSession { OpenAICompatibleClient.sharedSession }

    static let minimumCacheTokens = 512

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
            extraHeaders: ["anthropic-version": Self.apiVersion],
            provider: provider
        )
    }

    // MARK: - 请求体组装

    /// 将通用 `LLMRequest` 转换为 Anthropic `/v1/messages` 请求体。
    static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting
    ) -> Data {
        let systemText = request.messages
            .filter { $0.role == "system" }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")

        var chatMessages = encodeAnthropicMessages(from: request.messages)
        var mappedTools = encodeTools(from: request.tools)

        var body: [String: Any] = [
            "model": request.model,
            "max_tokens": max(1, request.maxTokens),
            "messages": chatMessages,
            "stream": request.stream,
        ]
        applyCacheBreakpoints(
            to: &body,
            chatMessages: &chatMessages,
            mappedTools: &mappedTools,
            systemText: systemText,
            request: request,
            provider: provider
        )
        applyThinkingConfig(to: &body, request: request, provider: provider)
        // anthropic-version 2026-10-21 起移除 temperature / top_p / top_k，不再发送。
        if !mappedTools.isEmpty {
            body["tools"] = mappedTools
            applyToolChoice(to: &body, request: request)
        }
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private static func applyCacheBreakpoints(
        to body: inout [String: Any],
        chatMessages: inout [[String: Any]],
        mappedTools: inout [[String: Any]],
        systemText: String,
        request: LLMRequest,
        provider: ProviderSetting
    ) {
        let cacheThreshold = Self.minimumCacheTokens
        let cacheControl = Self.cacheControl(for: request, provider: provider)
        let systemTokens = systemText.isEmpty ? 0 : TokenEstimator.estimate(systemText)
        if !systemText.isEmpty {
            // Anthropic 默认不自动缓存；system 达到 512 tokens 门槛时显式挂 ephemeral 断点。
            if systemTokens >= cacheThreshold {
                body["system"] = [[
                    "type": "text",
                    "text": systemText,
                    "cache_control": cacheControl,
                ]]
            } else {
                body["system"] = systemText
            }
        }

        let toolsTokens = estimateToolsTokens(mappedTools)
        if !mappedTools.isEmpty, (systemTokens + toolsTokens) >= cacheThreshold {
            mappedTools[mappedTools.count - 1]["cache_control"] = cacheControl
        }

        // 第二缓存断点挂在动态尾部工作区之前最后一条稳定的 assistant 历史消息上：
        // 若尾部存在断流续写三元组 [user, assistant(fragment), user(continueLastFragment)]，
        // 跳过整个三元组，避免把缓存断点错挂在动态工作区之后。
        let stableSearchEnd = stableHistorySearchEnd(for: chatMessages)
        guard stableSearchEnd > 0,
              let breakpointIdx = chatMessages[..<stableSearchEnd].lastIndex(where: {
                  ($0["role"] as? String) == "assistant"
              }) else {
            return
        }
        let historyPrefixTokens = chatMessages[...breakpointIdx].reduce(0) { sum, msg in
            sum + estimateMessageContentTokens(msg["content"])
        }
        guard (systemTokens + toolsTokens + historyPrefixTokens) >= cacheThreshold else {
            return
        }
        attachCacheControl(cacheControl, toMessageAt: breakpointIdx, in: &chatMessages)
        body["messages"] = chatMessages
    }

    private static func stableHistorySearchEnd(for chatMessages: [[String: Any]]) -> Int {
        guard chatMessages.count >= 3 else { return max(0, chatMessages.count - 1) }
        let last = chatMessages.count - 1
        let isContinueTuple = (chatMessages[last]["role"] as? String) == "user"
            && (chatMessages[last]["content"] as? String) == PromptLibrary.continueLastFragmentInstruction
            && (chatMessages[last - 1]["role"] as? String) == "assistant"
            && (chatMessages[last - 2]["role"] as? String) == "user"
        return isContinueTuple ? chatMessages.count - 3 : last
    }

    private static func attachCacheControl(
        _ cacheControl: [String: Any],
        toMessageAt index: Int,
        in chatMessages: inout [[String: Any]]
    ) {
        if let text = chatMessages[index]["content"] as? String {
            chatMessages[index]["content"] = [[
                "type": "text",
                "text": text,
                "cache_control": cacheControl,
            ]]
        } else if var blocks = chatMessages[index]["content"] as? [[String: Any]], !blocks.isEmpty {
            blocks[blocks.count - 1]["cache_control"] = cacheControl
            chatMessages[index]["content"] = blocks
        }
    }

    private static func applyThinkingConfig(
        to body: inout [String: Any],
        request: LLMRequest,
        provider: ProviderSetting
    ) {
        // Anthropic 不允许在强制 tool_choice 时开启 thinking。
        let resolved = request.resolveThinking(for: provider)
        guard resolved.isEnabled else { return }
        switch resolved.wireFormat {
        case .anthropicAdaptive:
            body["thinking"] = ["type": "adaptive"]
            body["output_config"] = ["effort": resolved.wireEffort]
        case .anthropicEffortOnly:
            body["output_config"] = ["effort": resolved.wireEffort]
        case .anthropicEnabledToggle:
            body["thinking"] = ["type": "enabled"]
        default:
            break
        }
    }

    private static func applyToolChoice(
        to body: inout [String: Any],
        request: LLMRequest
    ) {
        if let toolChoiceName = request.toolChoiceName, !toolChoiceName.isEmpty {
            var choice: [String: Any] = ["type": "tool", "name": toolChoiceName]
            if request.parallelToolCalls == false {
                choice["disable_parallel_tool_use"] = true
            }
            body["tool_choice"] = choice
        } else if request.parallelToolCalls == false {
            body["tool_choice"] = ["type": "auto", "disable_parallel_tool_use": true]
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
            do {
                let urlRequest = try makeRequest(
                    v1Subpath: "/messages",
                    body: Self.requestBody(for: req, provider: provider),
                    accept: "text/event-stream",
                    attemptId: req.attemptId
                )
                let bytes = try await LLMHTTPTransport.openBytes(urlRequest, session: session)
                try await consumeStream(
                    bytes,
                    request: req,
                    startsInsideThink: false,
                    continuation: continuation
                )
            } catch let LLMError.http(status, body)
                where !req.omitThinking
                    && Self.isUnsupportedThinking(status: status, body: body) {
                req.omitThinking = true
                req.attemptId = (req.attemptId ?? UUID().uuidString) + "-omit-thinking"
                let retryRequest = try makeRequest(
                    v1Subpath: "/messages",
                    body: Self.requestBody(for: req, provider: provider),
                    accept: "text/event-stream",
                    attemptId: req.attemptId
                )
                let retryBytes = try await LLMHTTPTransport.openBytes(retryRequest, session: session)
                try await consumeStream(
                    retryBytes,
                    request: req,
                    startsInsideThink: false,
                    continuation: continuation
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
        var pendingToolCalls: [Int: (id: String, name: String, json: String)] = [:]
        let decoder = JSONDecoder()
        defer {
            collector.reportUsageIfNeeded(
                providerKind: provider.kind.rawValue,
                request: request,
                onUsage: onUsage
            )
        }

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
                guard let data = payload.data(using: .utf8),
                      let event = autoreleasepool(invoking: { try? decoder.decode(StreamEvent.self, from: data) }) else {
                    collector.noteUndecodableLine()
                    continue
                }
                try handleStreamEvent(
                    event,
                    collector: &collector,
                    pendingToolCalls: &pendingToolCalls,
                    continuation: continuation
                )
            }
            if collector.sawDone { break }
        }

        let finalizedCalls: [LLMToolCall] = pendingToolCalls.keys.sorted().compactMap { idx in
            guard let item = pendingToolCalls[idx], !item.name.isEmpty else { return nil }
            let trimmed = item.json.trimmingCharacters(in: .whitespacesAndNewlines)
            return LLMToolCall(
                id: item.id,
                functionName: item.name,
                arguments: trimmed.isEmpty ? "{}" : item.json
            )
        }
        try collector.finishStream(
            continuation: continuation,
            pendingToolCalls: finalizedCalls
        )
    }

    private func handleStreamEvent(
        _ event: StreamEvent,
        collector: inout LLMStreamCollector,
        pendingToolCalls: inout [Int: (id: String, name: String, json: String)],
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
        switch event.type {
        case "content_block_start":
            guard event.content_block?.type == "tool_use" else { return }
            let idx = event.index ?? pendingToolCalls.count
            let id = event.content_block?.id ?? UUID().uuidString
            let name = event.content_block?.name ?? ""
            pendingToolCalls[idx] = (id: id, name: name, json: "")
            collector.noteEmitted()
        case "content_block_delta":
            if let thinking = event.delta?.thinking {
                collector.emitReasoning(thinking, continuation: continuation)
            }
            if let text = event.delta?.text {
                collector.emitProse(text, continuation: continuation)
            }
            if let partial = event.delta?.partial_json, !partial.isEmpty {
                let idx = event.index ?? 0
                if var current = pendingToolCalls[idx] {
                    current.json += partial
                    pendingToolCalls[idx] = current
                }
                collector.noteEmitted()
            }
        case "message_delta":
            if let reason = event.delta?.stop_reason, !reason.isEmpty {
                collector.finishReason = reason == "max_tokens" ? "length" : reason
            }
        case "message_stop":
            collector.sawDone = true
        default:
            break
        }
    }

    // MARK: - 非流式

    func complete(_ request: LLMRequest) async throws -> String {
        let response = try await sendMessage(request)
        if request.failOnLength, response.stop_reason == "max_tokens" {
            throw LLMError.truncated(detail: "finish_reason=max_tokens")
        }
        let rawText = response.content?
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined() ?? ""
        let split = ThinkTagStreamSplitter.stripThinkTags(
            from: rawText,
            startsInsideThink: false
        )
        let text = split.prose
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !split.reasoning.isEmpty {
                throw LLMError.emptyResponse(
                    detail: "仅返回思考内容（\(split.reasoning.count) 字），正文为空。"
                )
            }
            throw LLMError.emptyResponse(detail: "Anthropic 未返回任何文本块")
        }
        return text
    }

    private func sendMessage(_ request: LLMRequest) async throws -> MessageResponse {
        var req = request
        req.stream = false
        var data = Data()
        do {
            let urlRequest = try makeRequest(
                v1Subpath: "/messages",
                body: Self.requestBody(for: req, provider: provider),
                attemptId: req.attemptId
            )
            data = try await performData(urlRequest)
        } catch let LLMError.http(status, body)
            where !req.omitThinking
                && Self.isUnsupportedThinking(status: status, body: body) {
            req.omitThinking = true
            req.attemptId = (req.attemptId ?? UUID().uuidString) + "-omit-thinking"
            let retryRequest = try makeRequest(
                v1Subpath: "/messages",
                body: Self.requestBody(for: req, provider: provider),
                attemptId: req.attemptId
            )
            data = try await performData(retryRequest)
        }
        let decoded: MessageResponse
        do {
            decoded = try JSONDecoder().decode(MessageResponse.self, from: data)
        } catch {
            throw LLMError.decoding(error.localizedDescription)
        }
        if let error = decoded.error {
            throw LLMError.streamError(detail: error.detail)
        }
        let u = decoded.usage
        let promptTokens = (u?.input_tokens ?? 0)
            + (u?.cache_creation_input_tokens ?? 0)
            + (u?.cache_read_input_tokens ?? 0)
        let completionTokens = u?.output_tokens ?? 0
        let outputText = (decoded.content ?? [])
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined()
        let reasoningText = (decoded.content ?? [])
            .filter { $0.type == "thinking" }
            .compactMap { $0.thinking ?? $0.text }
            .joined()
        let toolCalls: [LLMToolCall] = (decoded.content ?? []).compactMap { block in
            guard block.type == "tool_use", let name = block.name else { return nil }
            let argsData = (try? JSONSerialization.data(withJSONObject: block.inputObject ?? [:])) ?? Data()
            let args = String(data: argsData, encoding: .utf8) ?? "{}"
            return LLMToolCall(id: block.id ?? "", functionName: name, arguments: args)
        }
        let hasPayload = !outputText.isEmpty
            || !reasoningText.isEmpty
            || !toolCalls.isEmpty
            || promptTokens > 0
            || completionTokens > 0
        let cachedReadTokens = u?.cache_read_input_tokens ?? 0
        let record = LLMTokenUsage.resolveRecord(
            reportedPrompt: promptTokens,
            reportedCompletion: completionTokens,
            reportedTotal: nil,
            reportedCached: cachedReadTokens,
            request: req,
            outputText: outputText,
            reasoningText: reasoningText,
            toolCalls: toolCalls,
            emittedAnything: hasPayload
        )
        if promptTokens > 0 {
            LLMTokenUsage.recordCacheObservation(
                provider: provider.kind.rawValue,
                promptTokens: promptTokens,
                cachedTokens: cachedReadTokens
            )
        }
        if record.totalTokens > 0 {
            onUsage?(record)
        }
        return decoded
    }

    // MARK: - 模型列表与连通性测试

    func listModels() async throws -> [String] {
        let urlRequest = try makeRequest(
            v1Subpath: "/models",
            base: provider.modelsBaseURL,
            body: nil
        )
        let data = try await performData(urlRequest)
        return try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: data, providerID: provider.id)
    }

    func testConnection() async throws {
        try await probeConnection(
            provider: provider,
            fallbackModel: provider.kind == .anthropic ? (ModelCatalog.latest(for: .anthropic) ?? "claude-opus-5-5") : nil,
            maxTokens: 16
        )
    }

    private func performData(_ urlRequest: URLRequest) async throws -> Data {
        try await LLMHTTPTransport.performData(urlRequest, session: session).0
    }
}
