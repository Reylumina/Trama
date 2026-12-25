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

import CoreContextKit
import CoreModelKit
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
        let hasResponsesSuffix = trimmed.lowercased().hasSuffix("/responses")
        let base: String
        let resolvedPath: String
        if hasResponsesSuffix {
            if path == "/responses" {
                base = trimmed
                resolvedPath = ""
            } else {
                base = String(trimmed.dropLast("/responses".count))
                resolvedPath = path
            }
        } else {
            base = trimmed
            resolvedPath = path
        }
        let url = try LLMHTTPTransport.endpointURL(base: base, path: resolvedPath)
        guard url.scheme != nil, url.host != nil else {
            throw LLMError.badURL(url.absoluteString)
        }
        return url
    }

    static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting
    ) -> Data {
        let resolved = request.resolveThinking(for: provider)
        var body = ResponsesRequestBody(
            model: request.model,
            input: encodeInputItems(from: request.messages),
            stream: request.stream,
            store: false,
            max_output_tokens: max(1, request.maxTokens)
        )

        if let tailInstruction = request.ephemeralTailInstruction?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !tailInstruction.isEmpty {
            body.instructions = tailInstruction
        }
        if let cacheKey = request.promptCacheKey?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !cacheKey.isEmpty {
            body.prompt_cache_key = cacheKey
        }

        if resolved.isEnabled {
            body.reasoning = ResponsesReasoning(effort: resolved.wireEffort, summary: "auto")
        } else {
            body.temperature = request.temperature
            if !resolved.omitThinking,
               case .openAIResponses = resolved.wireFormat {
                body.reasoning = ResponsesReasoning(effort: "none", summary: nil)
            }
        }

        let mappedTools = encodeTools(from: request.tools)
        if !mappedTools.isEmpty {
            body.tools = mappedTools
        }
        if let choiceName = request.toolChoiceName, !choiceName.isEmpty {
            body.tool_choice = ResponsesToolChoice(type: "function", name: choiceName)
        }
        body.parallel_tool_calls = request.parallelToolCalls

        return LLMWireJSON.encode(body)
    }

    private static func encodeInputItems(from messages: [LLMMessage]) -> [ResponsesInputItem] {
        let systemText = messages
            .filter { $0.role == .system }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")

        var inputItems: [ResponsesInputItem] = []
        if !systemText.isEmpty {
            inputItems.append(.message(
                role: "developer",
                content: [ResponsesContentPart(type: "input_text", text: systemText)]
            ))
        }

        for msg in messages where msg.role != .system {
            inputItems.append(contentsOf: encodeInputMessage(msg))
        }
        return inputItems
    }

    private static func encodeInputMessage(_ msg: LLMMessage) -> [ResponsesInputItem] {
        if msg.role == .tool {
            return [.functionCallOutput(callID: msg.toolCallID ?? "", output: msg.content)]
        }
        if msg.role == .assistant, let calls = msg.toolCalls, !calls.isEmpty {
            var items: [ResponsesInputItem] = []
            if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(.message(
                    role: "assistant",
                    content: [ResponsesContentPart(type: "output_text", text: msg.content)]
                ))
            }
            for call in calls {
                items.append(.functionCall(
                    callID: call.id,
                    name: call.functionName,
                    arguments: call.arguments
                ))
            }
            return items
        }
        let isAssistant = msg.role == .assistant
        return [.message(
            role: isAssistant ? "assistant" : "user",
            content: [ResponsesContentPart(
                type: isAssistant ? "output_text" : "input_text",
                text: msg.content
            )]
        )]
    }

    private static func encodeTools(from tools: [LLMToolDefinition]?) -> [ResponsesTool] {
        (tools ?? []).compactMap { tool in
            guard let parameters = JSONValue.parse(tool.parametersJSON) else { return nil }
            return ResponsesTool(
                type: "function",
                name: tool.name,
                description: tool.description,
                parameters: parameters
            )
        }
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

    private struct ResponsesToolCallAccumulator {
        private var order: [String] = []
        private var pending: [String: (callID: String, name: String, arguments: String)] = [:]

        mutating func applyOutputItem(_ item: ResponsesOutputItem, isDone: Bool) {
            let key = item.id ?? item.call_id ?? UUID().uuidString
            var entry = ensureEntry(for: key)
            if let cid = item.call_id, !cid.isEmpty { entry.callID = cid }
            if let name = item.name, !name.isEmpty { entry.name = name }
            if let args = item.arguments, !args.isEmpty, (isDone || entry.arguments.isEmpty) {
                entry.arguments = args
            }
            pending[key] = entry
        }

        mutating func appendArguments(_ delta: String, itemID: String?) {
            let key = itemID ?? order.last ?? "call_0"
            var entry = ensureEntry(for: key)
            entry.arguments += delta
            pending[key] = entry
        }

        mutating func replaceArguments(_ args: String, itemID: String?) {
            let key = itemID ?? order.last ?? "call_0"
            var entry = ensureEntry(for: key)
            entry.arguments = args
            pending[key] = entry
        }

        func finalizedCalls() -> [LLMToolCall] {
            order.compactMap { key in
                guard let entry = pending[key], !entry.name.isEmpty else { return nil }
                return LLMToolCall(
                    id: entry.callID.isEmpty ? key : entry.callID,
                    functionName: entry.name,
                    arguments: entry.arguments
                )
            }
        }

        private mutating func ensureEntry(for key: String) -> (callID: String, name: String, arguments: String) {
            if let existing = pending[key] {
                return existing
            }
            order.append(key)
            return (callID: "", name: "", arguments: "")
        }
    }

    private func consumeStream(
        _ bytes: URLSession.AsyncBytes,
        request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var collector = LLMStreamCollector(startsInsideThink: false)
        var toolCalls = ResponsesToolCallAccumulator()
        let decoder = JSONDecoder()

        defer {
            collector.reportUsageIfNeeded(
                providerKind: provider.kind.rawValue,
                request: request,
                pendingToolCalls: toolCalls.finalizedCalls(),
                onUsage: onUsage
            )
        }

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            collector.recordRawLine(rawLine)
            switch LLMHTTPTransport.parseSSELine(rawLine) {
            case .ignore:
                continue
            case .done:
                collector.sawDone = true
                break
            case .payload(let payload):
                guard let data = payload.data(using: .utf8),
                      let event = autoreleasepool(invoking: {
                          try? decoder.decode(ResponsesStreamEvent.self, from: data)
                      }) else {
                    collector.noteUndecodableLine()
                    continue
                }
                try handleStreamEvent(
                    event,
                    collector: &collector,
                    toolCalls: &toolCalls,
                    continuation: continuation
                )
            }
            if collector.sawDone { break }
        }

        try collector.finishStream(
            continuation: continuation,
            pendingToolCalls: toolCalls.finalizedCalls(),
            emptyDetailFallback: "Responses API 未返回任何内容",
            failOnTruncatedReason: request.failOnLength ? "max_output_tokens" : nil,
            truncatedMessage: "输出触及 max_output_tokens 上限被截断"
        )
    }

    private func handleStreamEvent(
        _ event: ResponsesStreamEvent,
        collector: inout LLMStreamCollector,
        toolCalls: inout ResponsesToolCallAccumulator,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        guard let eventType = event.type else { return }

        switch eventType {
        case "response.output_text.delta":
            if let delta = event.delta, !delta.isEmpty {
                collector.emitProse(delta, continuation: continuation)
            }

        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = event.delta, !delta.isEmpty {
                collector.emitReasoning(delta, continuation: continuation)
            }

        case "response.output_item.added", "response.output_item.done":
            guard let item = event.item, item.type == "function_call" else { return }
            toolCalls.applyOutputItem(item, isDone: eventType == "response.output_item.done")
            collector.noteEmitted()

        case "response.function_call_arguments.delta":
            if let delta = event.delta, !delta.isEmpty {
                toolCalls.appendArguments(delta, itemID: event.item_id)
                collector.noteEmitted()
            }

        case "response.function_call_arguments.done":
            if let args = event.arguments, !args.isEmpty {
                toolCalls.replaceArguments(args, itemID: event.item_id)
                collector.noteEmitted()
            }

        case "response.completed", "response.incomplete":
            guard let response = event.response else { return }
            if let reason = response.incomplete_details?.reason, !reason.isEmpty {
                collector.finishReason = reason
            } else if let status = response.status, !status.isEmpty {
                collector.finishReason = status == "completed" ? "stop" : status
            }
            if let usage = response.usage {
                collector.noteUsage(
                    prompt: usage.input_tokens,
                    completion: usage.output_tokens,
                    total: usage.total_tokens,
                    cached: usage.input_tokens_details?.cached_tokens
                )
            }

        case "response.failed":
            let detail = event.response?.errorDetail ?? event.errorDetail
            throw LLMError.streamError(detail: detail)

        case "error":
            throw LLMError.streamError(detail: event.errorDetail)

        default:
            break
        }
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
        guard let root = try? JSONDecoder().decode(ResponsesPayload.self, from: data) else {
            throw LLMError.decoding("无法解析 Responses API 返回 JSON")
        }
        if root.error != nil {
            throw LLMError.streamError(detail: root.errorDetail)
        }

        let extracted = Self.extractOutputParts(from: root)
        let joinedText = ThinkTagStreamSplitter.stripThinkTags(from: extracted.textParts.joined()).prose
        let incompleteReason = root.incomplete_details?.reason

        reportCompletionUsage(
            root.usage,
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
        from root: ResponsesPayload
    ) -> (textParts: [String], toolCalls: [LLMToolCall]) {
        var textParts: [String] = []
        var toolCalls: [LLMToolCall] = []

        for item in root.output ?? [] {
            switch item.type {
            case "message":
                for part in item.content ?? [] {
                    guard part.type == "output_text" || part.type == "text",
                          let text = part.text, !text.isEmpty else { continue }
                    textParts.append(text)
                }
            case "function_call":
                let name = (item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let callID = item.call_id ?? item.id ?? UUID().uuidString
                let args = item.arguments ?? "{}"
                toolCalls.append(LLMToolCall(id: callID, functionName: name, arguments: args))
            default:
                break
            }
        }
        if textParts.isEmpty, let directText = root.output_text, !directText.isEmpty {
            textParts.append(directText)
        }
        return (textParts, toolCalls)
    }

    private func reportCompletionUsage(
        _ usage: ResponsesUsage?,
        request: LLMRequest,
        outputText: String,
        toolCalls: [LLMToolCall]
    ) {
        LLMTokenUsage.recordAndReport(
            providerKind: provider.kind.rawValue,
            reportedPrompt: usage?.input_tokens,
            reportedCompletion: usage?.output_tokens,
            reportedTotal: usage?.total_tokens,
            reportedCached: usage?.input_tokens_details?.cached_tokens,
            request: request,
            outputText: outputText,
            toolCalls: toolCalls,
            emittedAnything: !outputText.isEmpty || !toolCalls.isEmpty,
            onUsage: onUsage
        )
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

    // MARK: - 线格式

    private struct ResponsesRequestBody: Encodable {
        var model: String
        var input: [ResponsesInputItem]
        var stream: Bool
        var store: Bool
        var max_output_tokens: Int
        var instructions: String? = nil
        var prompt_cache_key: String? = nil
        var reasoning: ResponsesReasoning? = nil
        var temperature: Double? = nil
        var tools: [ResponsesTool]? = nil
        var tool_choice: ResponsesToolChoice? = nil
        var parallel_tool_calls: Bool? = nil
    }

    private struct ResponsesReasoning: Encodable {
        var effort: String
        var summary: String? = nil
    }

    private struct ResponsesContentPart: Encodable {
        var type: String
        var text: String
    }

    private enum ResponsesInputItem: Encodable {
        case message(role: String, content: [ResponsesContentPart])
        case functionCall(callID: String, name: String, arguments: String)
        case functionCallOutput(callID: String, output: String)

        private enum CodingKeys: String, CodingKey {
            case type, role, content, call_id, name, arguments, output
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .message(let role, let content):
                try container.encode("message", forKey: .type)
                try container.encode(role, forKey: .role)
                try container.encode(content, forKey: .content)
            case .functionCall(let callID, let name, let arguments):
                try container.encode("function_call", forKey: .type)
                try container.encode(callID, forKey: .call_id)
                try container.encode(name, forKey: .name)
                try container.encode(arguments, forKey: .arguments)
            case .functionCallOutput(let callID, let output):
                try container.encode("function_call_output", forKey: .type)
                try container.encode(callID, forKey: .call_id)
                try container.encode(output, forKey: .output)
            }
        }
    }

    private struct ResponsesTool: Encodable {
        var type: String
        var name: String
        var description: String
        var parameters: JSONValue
    }

    private struct ResponsesToolChoice: Encodable {
        var type: String
        var name: String
    }

    private struct ResponsesError: Decodable {
        let message: String?
        let code: String?

        var detail: String? {
            if let message, !message.isEmpty { return message }
            if let code, !code.isEmpty { return code }
            return nil
        }
    }

    private struct ResponsesUsage: Decodable {
        struct InputTokensDetails: Decodable {
            let cached_tokens: Int?
        }

        let input_tokens: Int?
        let output_tokens: Int?
        let total_tokens: Int?
        let input_tokens_details: InputTokensDetails?
    }

    private struct ResponsesIncompleteDetails: Decodable {
        let reason: String?
    }

    private struct ResponsesOutputContent: Decodable {
        let type: String?
        let text: String?
    }

    private struct ResponsesOutputItem: Decodable {
        let type: String?
        let id: String?
        let call_id: String?
        let name: String?
        let arguments: String?
        let content: [ResponsesOutputContent]?
    }

    private struct ResponsesPayload: Decodable {
        let status: String?
        let output: [ResponsesOutputItem]?
        let output_text: String?
        let usage: ResponsesUsage?
        let incomplete_details: ResponsesIncompleteDetails?
        let error: ResponsesError?
        let message: String?

        var errorDetail: String {
            error?.detail ?? message.flatMap { $0.isEmpty ? nil : $0 } ?? "Responses API 返回错误"
        }
    }

    private struct ResponsesStreamEvent: Decodable {
        let type: String?
        let delta: String?
        let item_id: String?
        let arguments: String?
        let item: ResponsesOutputItem?
        let response: ResponsesPayload?
        let error: ResponsesError?
        let message: String?

        var errorDetail: String {
            error?.detail ?? message.flatMap { $0.isEmpty ? nil : $0 } ?? "Responses API 返回错误"
        }
    }
}
