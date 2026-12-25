// OpenAI Responses API 原生客户端（POST /responses）。
//
// 严格遵循 OpenAI Responses API（含 Open Responses 互操作规范）：
// - 无状态隐私默认 `store: false`，不将用户书稿留存在服务端；
// - 静态系统提示词作为 `input[0]` 的 developer 消息以保护缓存前缀，`instructions` 仅承载本轮临时尾部指令；
// - `input` 序列化多轮消息、`function_call` 与 `function_call_output`，并按需附带 `prompt_cache_key`；
// - 流式 SSE 完整消费 `response.output_text.delta`、`response.reasoning_summary_text.delta`、
//   `response.reasoning_text.delta`、`response.function_call_arguments.delta`、`response.output_item.*`、
//   `response.completed`、`response.incomplete` 与 `response.failed`；
// - 解析 `usage.input_tokens_details.cached_tokens` 并上报缓存命中观测。

import Foundation

final class OpenAIResponsesClient: LLMClient, @unchecked Sendable {

    private let baseURL: String
    private let apiKey: String
    private let provider: ProviderSetting
    private let onUsage: (@Sendable (LLMUsageRecord) -> Void)?

    private var session: URLSession { OpenAICompatibleClient.sharedSession }

    init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)? = nil
    ) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey
        self.provider = provider
        self.onUsage = onUsage
    }

    // MARK: - 端点与请求体

    static func endpointURL(baseURL: String, path: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else {
            throw LLMError.badURL(baseURL)
        }
        let target: String
        if path == "/responses" {
            if trimmed.hasSuffix("/responses") {
                target = trimmed
            } else {
                target = trimmed + "/responses"
            }
        } else if path == "/models" {
            if trimmed.hasSuffix("/responses") {
                let root = String(trimmed.dropLast("/responses".count))
                target = root + "/models"
            } else {
                target = trimmed + "/models"
            }
        } else {
            target = trimmed + path
        }
        guard let url = URL(string: target), url.scheme != nil, url.host != nil else {
            throw LLMError.badURL(target)
        }
        return url
    }

    static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting
    ) -> Data {
        let systemParts = request.messages
            .filter { $0.role == "system" }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        var inputItems: [[String: Any]] = []
        for msg in request.messages where msg.role != "system" {
            if msg.role == "tool" {
                inputItems.append([
                    "type": "function_call_output",
                    "call_id": msg.toolCallID ?? "",
                    "output": msg.content,
                ])
                continue
            }

            if msg.role == "assistant", let calls = msg.toolCalls, !calls.isEmpty {
                if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [["type": "output_text", "text": msg.content]],
                    ])
                }
                for call in calls {
                    inputItems.append([
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.functionName,
                        "arguments": call.arguments,
                    ])
                }
                continue
            }

            let isAssistant = msg.role == "assistant"
            inputItems.append([
                "type": "message",
                "role": isAssistant ? "assistant" : "user",
                "content": [[
                    "type": isAssistant ? "output_text" : "input_text",
                    "text": msg.content,
                ]],
            ])
        }

        let systemText = systemParts.joined(separator: "\n\n")
        if !systemText.isEmpty {
            inputItems.insert([
                "type": "message",
                "role": "developer",
                "content": [["type": "input_text", "text": systemText]],
            ], at: 0)
        }

        let resolved = request.resolveThinking(for: provider)

        var body: [String: Any] = [
            "model": request.model,
            "input": inputItems,
            "stream": request.stream,
            "store": false,
            "max_output_tokens": max(1, request.maxTokens),
        ]

        if let tailInstruction = request.ephemeralTailInstruction?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !tailInstruction.isEmpty {
            body["instructions"] = tailInstruction
        }
        if let cacheKey = request.promptCacheKey?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !cacheKey.isEmpty {
            body["prompt_cache_key"] = cacheKey
        }

        if resolved.isEnabled {
            body["reasoning"] = [
                "effort": resolved.wireEffort,
                "summary": "auto",
            ]
        } else {
            body["temperature"] = request.temperature
            if !resolved.omitThinking,
               case .openAIResponses = resolved.wireFormat {
                body["reasoning"] = ["effort": "none"]
            }
        }

        if let tools = request.tools, !tools.isEmpty {
            let mapped: [[String: Any]] = tools.compactMap { tool in
                guard let data = tool.parametersJSON.data(using: .utf8),
                      let params = try? JSONSerialization.jsonObject(with: data) else {
                    return nil
                }
                return [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": params,
                ]
            }
            if !mapped.isEmpty {
                body["tools"] = mapped
            }
        }

        if let choiceName = request.toolChoiceName, !choiceName.isEmpty {
            body["tool_choice"] = [
                "type": "function",
                "name": choiceName,
            ]
        }
        if let parallel = request.parallelToolCalls {
            body["parallel_tool_calls"] = parallel
        }

        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private func makeRequest(
        path: String,
        base: String? = nil,
        method: String = "POST",
        body: Data? = nil,
        accept: String = "application/json",
        attemptId: String? = nil
    ) throws -> URLRequest {
        let url = try Self.endpointURL(baseURL: base ?? baseURL, path: path)
        return LLMHTTPTransport.makeRequest(
            url: url,
            method: method,
            body: body,
            accept: accept,
            attemptId: attemptId,
            authHeader: apiKey.isEmpty ? nil : ("Authorization", "Bearer \(apiKey)"),
            provider: provider,
            timeoutInterval: 180
        )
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
                    path: "/responses",
                    body: Self.requestBody(for: req, provider: provider),
                    accept: "text/event-stream",
                    attemptId: req.attemptId
                )
                let bytes = try await LLMHTTPTransport.openBytes(urlRequest, session: session)
                try await consumeStream(bytes, request: req, continuation: continuation)
            } catch let LLMError.http(status, body)
                where !req.omitThinking
                    && OpenAICompatibleClient.isUnsupportedReasoning(status: status, body: body) {
                req.omitThinking = true
                req.attemptId = (req.attemptId ?? UUID().uuidString) + "-omit-thinking"
                let retryRequest = try makeRequest(
                    path: "/responses",
                    body: Self.requestBody(for: req, provider: provider),
                    accept: "text/event-stream",
                    attemptId: req.attemptId
                )
                let retryBytes = try await LLMHTTPTransport.openBytes(retryRequest, session: session)
                try await consumeStream(retryBytes, request: req, continuation: continuation)
            }
        }
    }

    private func consumeStream(
        _ bytes: URLSession.AsyncBytes,
        request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var splitter = ThinkTagStreamSplitter()
        var emittedAnything = false
        var finishReason: String?
        var accumulatedOutput = ""
        var accumulatedReasoning = ""
        var reportedInputTokens: Int?
        var reportedOutputTokens: Int?
        var reportedTotalTokens: Int?
        var reportedCachedTokens: Int?
        var toolOrder: [String] = []
        var pendingToolCalls: [String: (callID: String, name: String, arguments: String)] = [:]

        defer {
            let finalCalls = toolOrder.compactMap { key -> LLMToolCall? in
                guard let entry = pendingToolCalls[key], !entry.name.isEmpty else { return nil }
                return LLMToolCall(
                    id: entry.callID.isEmpty ? key : entry.callID,
                    functionName: entry.name,
                    arguments: entry.arguments
                )
            }
            let record = LLMTokenUsage.resolveRecord(
                reportedPrompt: reportedInputTokens,
                reportedCompletion: reportedOutputTokens,
                reportedTotal: reportedTotalTokens,
                reportedCached: reportedCachedTokens,
                request: request,
                outputText: accumulatedOutput,
                reasoningText: accumulatedReasoning,
                toolCalls: finalCalls,
                emittedAnything: emittedAnything
            )
            if let promptTokens = reportedInputTokens, promptTokens > 0 {
                LLMTokenUsage.recordCacheObservation(
                    provider: provider.kind.rawValue,
                    promptTokens: promptTokens,
                    cachedTokens: reportedCachedTokens ?? 0
                )
            }
            if record.totalTokens > 0 {
                onUsage?(record)
            }
        }

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload.isEmpty { continue }
            if payload == "[DONE]" { break }

            let obj: [String: Any]? = autoreleasepool {
                guard let data = payload.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
            guard let obj, let eventType = obj["type"] as? String else { continue }

            switch eventType {
            case "response.output_text.delta":
                if let delta = obj["delta"] as? String, !delta.isEmpty {
                    LLMHTTPTransport.emitSplitEvents(
                        splitter.push(delta),
                        output: &accumulatedOutput,
                        reasoning: &accumulatedReasoning,
                        emitted: &emittedAnything,
                        continuation: continuation
                    )
                }

            case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                if let delta = obj["delta"] as? String, !delta.isEmpty {
                    emittedAnything = true
                    accumulatedReasoning += delta
                    continuation.yield(.reasoning(delta))
                }

            case "response.output_item.added", "response.output_item.done":
                if let item = obj["item"] as? [String: Any],
                   (item["type"] as? String) == "function_call" {
                    let key = (item["id"] as? String)
                        ?? (item["call_id"] as? String)
                        ?? UUID().uuidString
                    if pendingToolCalls[key] == nil {
                        toolOrder.append(key)
                    }
                    var entry = pendingToolCalls[key] ?? (callID: "", name: "", arguments: "")
                    if let cid = item["call_id"] as? String, !cid.isEmpty { entry.callID = cid }
                    if let name = item["name"] as? String, !name.isEmpty { entry.name = name }
                    if let args = item["arguments"] as? String, !args.isEmpty {
                        if eventType == "response.output_item.done" || entry.arguments.isEmpty {
                            entry.arguments = args
                        }
                    }
                    pendingToolCalls[key] = entry
                    emittedAnything = true
                }

            case "response.function_call_arguments.delta":
                if let delta = obj["delta"] as? String, !delta.isEmpty {
                    let key = (obj["item_id"] as? String) ?? toolOrder.last ?? "call_0"
                    if pendingToolCalls[key] == nil {
                        toolOrder.append(key)
                    }
                    var entry = pendingToolCalls[key] ?? (callID: "", name: "", arguments: "")
                    entry.arguments += delta
                    pendingToolCalls[key] = entry
                    emittedAnything = true
                }

            case "response.function_call_arguments.done":
                if let args = obj["arguments"] as? String, !args.isEmpty {
                    let key = (obj["item_id"] as? String) ?? toolOrder.last ?? "call_0"
                    if pendingToolCalls[key] == nil {
                        toolOrder.append(key)
                    }
                    var entry = pendingToolCalls[key] ?? (callID: "", name: "", arguments: "")
                    entry.arguments = args
                    pendingToolCalls[key] = entry
                    emittedAnything = true
                }

            case "response.completed", "response.incomplete":
                if let response = obj["response"] as? [String: Any] {
                    if let incomplete = response["incomplete_details"] as? [String: Any],
                       let reason = incomplete["reason"] as? String,
                       !reason.isEmpty {
                        finishReason = reason
                    } else if let status = response["status"] as? String, !status.isEmpty {
                        finishReason = status == "completed" ? "stop" : status
                    }
                    if let usage = response["usage"] as? [String: Any] {
                        reportedInputTokens = usage["input_tokens"] as? Int
                        reportedOutputTokens = usage["output_tokens"] as? Int
                        reportedTotalTokens = usage["total_tokens"] as? Int
                        if let details = usage["input_tokens_details"] as? [String: Any] {
                            reportedCachedTokens = details["cached_tokens"] as? Int
                        }
                    }
                }

            case "response.failed":
                let detail = Self.extractErrorDetail(from: obj["response"] as? [String: Any] ?? obj)
                throw LLMError.streamError(detail: detail)

            case "error":
                let detail = Self.extractErrorDetail(from: obj)
                throw LLMError.streamError(detail: detail)

            default:
                break
            }
        }

        LLMHTTPTransport.emitSplitEvents(
            splitter.finish(),
            output: &accumulatedOutput,
            reasoning: &accumulatedReasoning,
            emitted: &emittedAnything,
            continuation: continuation
        )

        let collectedCalls: [LLMToolCall] = toolOrder.compactMap { key in
            guard let entry = pendingToolCalls[key], !entry.name.isEmpty else { return nil }
            return LLMToolCall(
                id: entry.callID.isEmpty ? key : entry.callID,
                functionName: entry.name,
                arguments: entry.arguments
            )
        }
        if !collectedCalls.isEmpty {
            continuation.yield(.toolCalls(collectedCalls))
        }

        if request.failOnLength, finishReason == "max_output_tokens" {
            throw LLMError.truncated(detail: "输出触及 max_output_tokens 上限被截断")
        }
        if !emittedAnything && collectedCalls.isEmpty {
            throw LLMError.emptyResponse(detail: "Responses API 未返回任何内容")
        }
        continuation.yield(.finished(reason: finishReason))
        continuation.finish()
    }

    // MARK: - 非流式

    func complete(_ request: LLMRequest) async throws -> String {
        let parsed = try await performComplete(request)
        if request.failOnLength, parsed.incompleteReason == "max_output_tokens" {
            throw LLMError.truncated(detail: "输出触及 max_output_tokens 上限被截断")
        }
        if parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LLMError.emptyResponse(detail: "Responses API 返回空内容")
        }
        return parsed.text
    }

    private struct CompletedResponse {
        var text: String
        var toolCalls: [LLMToolCall]
        var incompleteReason: String?
    }

    private func performComplete(_ request: LLMRequest) async throws -> CompletedResponse {
        var req = request
        req.stream = false
        var data = Data()
        do {
            let urlRequest = try makeRequest(
                path: "/responses",
                body: Self.requestBody(for: req, provider: provider),
                attemptId: req.attemptId
            )
            (data, _) = try await LLMHTTPTransport.performData(urlRequest, session: session)
        } catch let LLMError.http(status, body)
            where !req.omitThinking
                && OpenAICompatibleClient.isUnsupportedReasoning(status: status, body: body) {
            req.omitThinking = true
            req.attemptId = (req.attemptId ?? UUID().uuidString) + "-omit-thinking"
            let retryRequest = try makeRequest(
                path: "/responses",
                body: Self.requestBody(for: req, provider: provider),
                attemptId: req.attemptId
            )
            (data, _) = try await LLMHTTPTransport.performData(retryRequest, session: session)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decoding("无法解析 Responses API 返回 JSON")
        }
        if let err = root["error"], !(err is NSNull) {
            throw LLMError.streamError(detail: Self.extractErrorDetail(from: root))
        }

        let extracted = Self.extractOutputParts(from: root)
        let joinedText = ThinkTagStreamSplitter.stripThinkTags(from: extracted.textParts.joined()).prose
        let incompleteReason = (root["incomplete_details"] as? [String: Any])?["reason"] as? String

        reportCompletionUsage(
            root["usage"] as? [String: Any],
            request: req,
            outputText: joinedText,
            toolCalls: extracted.toolCalls
        )

        return CompletedResponse(
            text: joinedText,
            toolCalls: extracted.toolCalls,
            incompleteReason: incompleteReason
        )
    }

    private static func extractOutputParts(
        from root: [String: Any]
    ) -> (textParts: [String], toolCalls: [LLMToolCall]) {
        var textParts: [String] = []
        var toolCalls: [LLMToolCall] = []

        for item in (root["output"] as? [[String: Any]]) ?? [] {
            let type = item["type"] as? String ?? ""
            switch type {
            case "message":
                for part in (item["content"] as? [[String: Any]]) ?? [] {
                    let partType = part["type"] as? String ?? ""
                    guard (partType == "output_text" || partType == "text"),
                          let text = part["text"] as? String, !text.isEmpty else { continue }
                    textParts.append(text)
                }
            case "function_call":
                let name = (item["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
                let args = item["arguments"] as? String ?? "{}"
                toolCalls.append(LLMToolCall(id: callID, functionName: name, arguments: args))
            default:
                break
            }
        }
        if textParts.isEmpty, let directText = root["output_text"] as? String, !directText.isEmpty {
            textParts.append(directText)
        }
        return (textParts, toolCalls)
    }

    private func reportCompletionUsage(
        _ usage: [String: Any]?,
        request: LLMRequest,
        outputText: String,
        toolCalls: [LLMToolCall]
    ) {
        let inputTokens = usage?["input_tokens"] as? Int
        let outputTokens = usage?["output_tokens"] as? Int
        let totalTokens = usage?["total_tokens"] as? Int
        let cachedTokens = (usage?["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
        let record = LLMTokenUsage.resolveRecord(
            reportedPrompt: inputTokens,
            reportedCompletion: outputTokens,
            reportedTotal: totalTokens,
            reportedCached: cachedTokens,
            request: request,
            outputText: outputText,
            toolCalls: toolCalls,
            emittedAnything: !outputText.isEmpty || !toolCalls.isEmpty
        )
        if let inputTokens, inputTokens > 0 {
            LLMTokenUsage.recordCacheObservation(
                provider: provider.kind.rawValue,
                promptTokens: inputTokens,
                cachedTokens: cachedTokens ?? 0
            )
        }
        if record.totalTokens > 0 {
            onUsage?(record)
        }
    }

    // MARK: - 模型列表与连通测试

    func listModels() async throws -> [String] {
        let urlRequest = try makeRequest(
            path: "/models",
            base: provider.modelsBaseURL,
            method: "GET"
        )
        let (data, _) = try await LLMHTTPTransport.performData(urlRequest, session: session)
        return try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: data, providerID: provider.id)
    }

    func testConnection() async throws {
        try await probeConnection(provider: provider, maxTokens: 16)
    }

    private static func extractErrorDetail(from object: [String: Any]) -> String {
        if let err = object["error"] as? [String: Any] {
            if let message = err["message"] as? String, !message.isEmpty {
                return message
            }
            if let code = err["code"] as? String, !code.isEmpty {
                return code
            }
        }
        if let message = object["message"] as? String, !message.isEmpty {
            return message
        }
        return "Responses API 返回错误"
    }
}
