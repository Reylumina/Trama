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

    static func cacheControl(for request: LLMRequest, provider: ProviderSetting) -> [String: Any] {
        if request.extendedCacheTTL && provider.kind == .anthropic {
            return ["type": "ephemeral", "ttl": "1h"]
        }
        return ["type": "ephemeral"]
    }

    static func isUnsupportedThinking(status: Int, body: String) -> Bool {
        guard status == 400 else { return false }
        let lower = body.lowercased()
        return lower.contains("thinking") || lower.contains("output_config")
    }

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

        // Anthropic 要求非 system 消息从 user 开始且角色交替；连续同角色合并，同时支持工具调用与结果块。
        var chatMessages: [[String: Any]] = []
        for msg in request.messages where msg.role != "system" {
            if msg.role == "tool" {
                let toolResultBlock: [String: Any] = [
                    "type": "tool_result",
                    "tool_use_id": msg.toolCallID ?? "",
                    "content": msg.content,
                ]
                if let lastRole = chatMessages.last?["role"] as? String, lastRole == "user" {
                    var blocks: [[String: Any]]
                    if let existingBlocks = chatMessages.last?["content"] as? [[String: Any]] {
                        blocks = existingBlocks
                    } else if let prev = chatMessages.last?["content"] as? String {
                        blocks = prev.isEmpty ? [] : [["type": "text", "text": prev]]
                    } else {
                        blocks = []
                    }
                    blocks.append(toolResultBlock)
                    chatMessages[chatMessages.count - 1]["content"] = blocks
                } else {
                    chatMessages.append(["role": "user", "content": [toolResultBlock]])
                }
                continue
            }

            if msg.role == "assistant", let toolCalls = msg.toolCalls, !toolCalls.isEmpty {
                var blocks: [[String: Any]] = []
                if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(["type": "text", "text": msg.content])
                }
                for call in toolCalls {
                    let parsedInput: Any
                    if let data = call.arguments.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) {
                        parsedInput = obj
                    } else {
                        parsedInput = [String: Any]()
                    }
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.functionName,
                        "input": parsedInput,
                    ])
                }
                if let lastRole = chatMessages.last?["role"] as? String, lastRole == "assistant" {
                    var mergedBlocks: [[String: Any]]
                    if let existingBlocks = chatMessages.last?["content"] as? [[String: Any]] {
                        mergedBlocks = existingBlocks
                    } else if let prevText = chatMessages.last?["content"] as? String,
                              !prevText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        mergedBlocks = [["type": "text", "text": prevText]]
                    } else {
                        mergedBlocks = []
                    }
                    mergedBlocks.append(contentsOf: blocks)
                    chatMessages[chatMessages.count - 1]["content"] = mergedBlocks
                } else {
                    chatMessages.append(["role": "assistant", "content": blocks])
                }
                continue
            }

            let role = msg.role == "assistant" ? "assistant" : "user"
            if let lastRole = chatMessages.last?["role"] as? String, lastRole == role,
               let prev = chatMessages.last?["content"] as? String {
                chatMessages[chatMessages.count - 1]["content"] = prev + "\n\n" + msg.content
            } else if let lastRole = chatMessages.last?["role"] as? String, lastRole == role,
                      var blocks = chatMessages.last?["content"] as? [[String: Any]] {
                if !msg.content.isEmpty {
                    blocks.append(["type": "text", "text": msg.content])
                }
                chatMessages[chatMessages.count - 1]["content"] = blocks
            } else {
                chatMessages.append(["role": role, "content": msg.content])
            }
        }
        if chatMessages.first?["role"] as? String == "assistant" {
            chatMessages.insert(["role": "user", "content": " "], at: 0)
        }
        if chatMessages.isEmpty {
            chatMessages.append(["role": "user", "content": " "])
        }

        var body: [String: Any] = [
            "model": request.model,
            "max_tokens": max(1, request.maxTokens),
            "messages": chatMessages,
            "stream": request.stream,
        ]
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

        var mappedTools: [[String: Any]] = (request.tools ?? []).compactMap { tool in
            guard let data = tool.parametersJSON.data(using: .utf8),
                  let params = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }
            return [
                "name": tool.name,
                "description": tool.description,
                "input_schema": params,
            ]
        }
        let toolsTokens = estimateToolsTokens(mappedTools)
        if !mappedTools.isEmpty, (systemTokens + toolsTokens) >= cacheThreshold {
            mappedTools[mappedTools.count - 1]["cache_control"] = cacheControl
        }
        // 第二缓存断点挂在动态尾部工作区之前最后一条稳定的 assistant 历史消息上：
        // 若尾部存在断流续写三元组 [user(动态工作区), assistant(fragment), user(continueLastFragment)]，
        // 必须跳过整个尾部三元组，避免把缓存断点错挂在动态工作区之后导致每轮失效。
        let stableSearchEnd: Int
        if chatMessages.count >= 3,
           (chatMessages[chatMessages.count - 1]["role"] as? String) == "user",
           (chatMessages[chatMessages.count - 1]["content"] as? String) == PromptLibrary.continueLastFragmentInstruction,
           (chatMessages[chatMessages.count - 2]["role"] as? String) == "assistant",
           (chatMessages[chatMessages.count - 3]["role"] as? String) == "user" {
            stableSearchEnd = chatMessages.count - 3
        } else {
            stableSearchEnd = max(0, chatMessages.count - 1)
        }
        if stableSearchEnd > 0,
           let stableBreakpointIdx = chatMessages[..<stableSearchEnd].lastIndex(where: {
               ($0["role"] as? String) == "assistant"
           }) {
            let historyPrefixTokens = chatMessages[...stableBreakpointIdx].reduce(0) { sum, msg in
                sum + estimateMessageContentTokens(msg["content"])
            }
            let prefixTokens = systemTokens + toolsTokens + historyPrefixTokens
            if prefixTokens >= cacheThreshold {
                if let text = chatMessages[stableBreakpointIdx]["content"] as? String {
                    chatMessages[stableBreakpointIdx]["content"] = [[
                        "type": "text",
                        "text": text,
                        "cache_control": cacheControl,
                    ]]
                    body["messages"] = chatMessages
                } else if var blocks = chatMessages[stableBreakpointIdx]["content"] as? [[String: Any]],
                          !blocks.isEmpty {
                    blocks[blocks.count - 1]["cache_control"] = cacheControl
                    chatMessages[stableBreakpointIdx]["content"] = blocks
                    body["messages"] = chatMessages
                }
            }
        }
        // Anthropic 不允许在强制 tool_choice 时开启 thinking。
        let resolved = request.resolveThinking(for: provider)
        if resolved.isEnabled {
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
        // anthropic-version 2026-10-21 起移除 temperature / top_p / top_k，不再发送。

        if !mappedTools.isEmpty {
            body["tools"] = mappedTools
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

        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private static func estimateToolsTokens(_ mappedTools: [[String: Any]]) -> Int {
        guard !mappedTools.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: mappedTools, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return 0
        }
        return TokenEstimator.estimate(json)
    }

    private static func estimateMessageContentTokens(_ content: Any?) -> Int {
        if let text = content as? String {
            return text.isEmpty ? 0 : TokenEstimator.estimate(text)
        }
        if let blocks = content as? [[String: Any]] {
            return blocks.reduce(0) { sum, block in
                var blockTokens = 0
                if let text = block["text"] as? String, !text.isEmpty {
                    blockTokens += TokenEstimator.estimate(text)
                }
                if let toolResult = block["content"] as? String, !toolResult.isEmpty {
                    blockTokens += TokenEstimator.estimate(toolResult)
                }
                if let name = block["name"] as? String, !name.isEmpty {
                    blockTokens += TokenEstimator.estimate(name)
                }
                if let input = block["input"],
                   JSONSerialization.isValidJSONObject(input),
                   let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]),
                   let json = String(data: data, encoding: .utf8) {
                    blockTokens += TokenEstimator.estimate(json)
                }
                return sum + blockTokens
            }
        }
        return 0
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
        var stopReason: String?
        var emittedAnything = false
        var sawStop = false
        var undecodableLines = 0
        var inputTokens = 0
        var cachedReadTokens = 0
        var outputTokens = 0
        var accumulatedOutput = ""
        var accumulatedReasoning = ""
        var emittedToolCalls: [LLMToolCall] = []
        defer {
            if inputTokens > 0 || cachedReadTokens > 0 {
                LLMTokenUsage.recordCacheObservation(
                    provider: provider.kind.rawValue,
                    promptTokens: inputTokens,
                    cachedTokens: cachedReadTokens
                )
            }
            let record = LLMTokenUsage.resolveRecord(
                reportedPrompt: inputTokens,
                reportedCompletion: outputTokens,
                reportedTotal: nil,
                reportedCached: cachedReadTokens,
                request: request,
                outputText: accumulatedOutput,
                reasoningText: accumulatedReasoning,
                toolCalls: emittedToolCalls,
                emittedAnything: emittedAnything || inputTokens > 0 || outputTokens > 0
            )
            if record.totalTokens > 0 {
                onUsage?(record)
            }
        }
        var rawLog: [String] = []
        let decoder = JSONDecoder()
        var splitter = ThinkTagStreamSplitter(startsInsideThink: startsInsideThink)
        var pendingToolCalls: [Int: (id: String, name: String, json: String)] = [:]

        for try await line in bytes.lines {
            if Task.isCancelled {
                continuation.finish(throwing: LLMError.cancelled)
                return
            }
            if rawLog.count < 40, !line.isEmpty {
                rawLog.append(line)
            }
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { continue }
            if payload == "[DONE]" {
                sawStop = true
                break
            }
            guard let data = payload.data(using: .utf8),
                  let event = autoreleasepool(invoking: { try? decoder.decode(StreamEvent.self, from: data) }) else {
                undecodableLines += 1
                continue
            }

            if let error = event.error {
                throw LLMError.streamError(detail: error.detail)
            }
            if let usage = event.message?.usage ?? event.usage {
                let promptSum = (usage.input_tokens ?? 0)
                    + (usage.cache_creation_input_tokens ?? 0)
                    + (usage.cache_read_input_tokens ?? 0)
                if promptSum > 0 {
                    inputTokens = max(inputTokens, promptSum)
                }
                if let cachedRead = usage.cache_read_input_tokens, cachedRead > 0 {
                    cachedReadTokens = max(cachedReadTokens, cachedRead)
                }
                if let out = usage.output_tokens, out > 0 {
                    outputTokens = max(outputTokens, out)
                }
            }
            switch event.type {
            case "content_block_start":
                if event.content_block?.type == "tool_use" {
                    let idx = event.index ?? pendingToolCalls.count
                    let id = event.content_block?.id ?? UUID().uuidString
                    let name = event.content_block?.name ?? ""
                    pendingToolCalls[idx] = (id: id, name: name, json: "")
                    emittedAnything = true
                }
            case "content_block_delta":
                if let thinking = event.delta?.thinking, !thinking.isEmpty {
                    emittedAnything = true
                    accumulatedReasoning += thinking
                    continuation.yield(.reasoning(thinking))
                }
                if let text = event.delta?.text, !text.isEmpty {
                    LLMHTTPTransport.emitSplitEvents(
                        splitter.push(text),
                        output: &accumulatedOutput,
                        reasoning: &accumulatedReasoning,
                        emitted: &emittedAnything,
                        continuation: continuation
                    )
                }
                if let partial = event.delta?.partial_json, !partial.isEmpty {
                    let idx = event.index ?? 0
                    if var current = pendingToolCalls[idx] {
                        current.json += partial
                        pendingToolCalls[idx] = current
                    }
                    emittedAnything = true
                }
            case "message_delta":
                if let reason = event.delta?.stop_reason, !reason.isEmpty {
                    stopReason = reason == "max_tokens" ? "length" : reason
                }
            case "message_stop":
                sawStop = true
            default:
                break
            }
        }

        for splitEvent in splitter.finish() {
            emittedAnything = true
            switch splitEvent {
            case .delta(let delta):
                accumulatedOutput += delta
            case .reasoning(let delta):
                accumulatedReasoning += delta
            case .toolCalls, .finished:
                break
            }
            continuation.yield(splitEvent)
        }

        if !pendingToolCalls.isEmpty {
            let calls: [LLMToolCall] = pendingToolCalls.keys.sorted().compactMap { idx in
                guard let item = pendingToolCalls[idx], !item.name.isEmpty else { return nil }
                let trimmed = item.json.trimmingCharacters(in: .whitespacesAndNewlines)
                return LLMToolCall(
                    id: item.id,
                    functionName: item.name,
                    arguments: trimmed.isEmpty ? "{}" : item.json
                )
            }
            if !calls.isEmpty {
                emittedAnything = true
                emittedToolCalls = calls
                continuation.yield(.toolCalls(calls))
            }
        }

        if emittedAnything, undecodableLines > 0, stopReason == nil, !sawStop {
            throw LLMError.streamError(
                detail: "流中有 \(undecodableLines) 行无法解析，且未收到结束标记；本次回复可能不完整。"
            )
        }

        if !emittedAnything {
            let detail = rawLog.joined(separator: " / ")
            continuation.finish(
                throwing: LLMError.emptyResponse(
                    detail: detail.isEmpty ? "（连接建立但没有收到任何 SSE 行）" : detail
                )
            )
            return
        }

        continuation.yield(.finished(reason: stopReason))
        continuation.finish()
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

    // MARK: - 响应模型

    private struct APIError: Decodable {
        let type: String?
        let message: String?

        var detail: String {
            let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !msg.isEmpty {
                if let type, !type.isEmpty { return "\(type)：\(msg)" }
                return msg
            }
            return type ?? "服务端返回了错误"
        }
    }

    private struct UsagePayload: Decodable {
        let input_tokens: Int?
        let output_tokens: Int?
        let cache_creation_input_tokens: Int?
        let cache_read_input_tokens: Int?
    }

    private struct StreamEvent: Decodable {
        struct ContentBlock: Decodable {
            let type: String?
            let id: String?
            let name: String?
        }
        struct Delta: Decodable {
            let type: String?
            let text: String?
            let thinking: String?
            let partial_json: String?
            let stop_reason: String?
        }
        struct MessageStartPayload: Decodable {
            let usage: UsagePayload?
        }
        let type: String?
        let index: Int?
        let content_block: ContentBlock?
        let delta: Delta?
        let message: MessageStartPayload?
        let usage: UsagePayload?
        let error: APIError?
    }

    private struct MessageResponse: Decodable {
        struct ContentBlock: Decodable {
            let type: String
            let text: String?
            let thinking: String?
            let id: String?
            let name: String?
            let input: AnyCodableValue?

            var inputObject: Any? { input?.jsonValue }
        }
        let content: [ContentBlock]?
        let stop_reason: String?
        let usage: UsagePayload?
        let error: APIError?
    }
}

/// 轻量 JSON 值包装，用于将 Anthropic `tool_use.input` 还原为 JSON 字符串。
private enum AnyCodableValue: Decodable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let b = try? container.decode(Bool.self) { self = .bool(b); return }
        if let d = try? container.decode(Double.self) { self = .number(d); return }
        if let s = try? container.decode(String.self) { self = .string(s); return }
        if let arr = try? container.decode([AnyCodableValue].self) { self = .array(arr); return }
        if let obj = try? container.decode([String: AnyCodableValue].self) { self = .object(obj); return }
        self = .null
    }

    var jsonValue: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .array(let arr): return arr.map(\.jsonValue)
        case .object(let obj): return obj.mapValues(\.jsonValue)
        case .null: return NSNull()
        }
    }
}
