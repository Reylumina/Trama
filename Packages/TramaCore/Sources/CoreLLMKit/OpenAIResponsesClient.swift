// OpenAI Responses API 纯编解码器（POST /responses）。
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
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct OpenAIResponsesClient: LLMWireCodec {
    private let baseURL: String
    private let apiKey: String
    public let provider: ProviderSetting
    private let thinkingCache: ModelThinkingCache

    public var probeMaxTokens: Int { 16 }
    public var emptyResponseDetail: String { "Responses API 返回空内容" }
    public var usesThinkTagSplitter: Bool { false }

    public init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting,
        thinkingCache: ModelThinkingCache = .shared
    ) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey
        self.provider = provider
        self.thinkingCache = thinkingCache
    }

    // MARK: - 端点与请求体

    public static func endpointURL(baseURL: String, path: String) throws -> URL {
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

    public static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting,
        thinkingCache: ModelThinkingCache = .shared
    ) -> Data {
        let resolved = request.resolveThinking(for: provider, thinkingCache: thinkingCache)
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

        if resolved.shouldSendTemperature {
            body.temperature = request.temperature
        }
        if resolved.isEnabled {
            body.reasoning = ResponsesReasoning(effort: resolved.wireEffort, summary: "auto")
        } else if !resolved.omitThinking,
                  case .openAIResponses = resolved.wireFormat {
            body.reasoning = ResponsesReasoning(effort: "none", summary: nil)
        }

        let mappedTools = encodeTools(from: request.tools)
        if !mappedTools.isEmpty {
            body.tools = mappedTools
            if let choiceName = request.toolChoiceName, !choiceName.isEmpty {
                body.tool_choice = ResponsesToolChoice(type: "function", name: choiceName)
            }
            body.parallel_tool_calls = request.parallelToolCalls
        }
        if let format = request.responseFormat {
            body.text = ResponsesTextConfig(format: encodeResponseFormat(format))
        }

        return LLMWireJSON.encode(body)
    }

    private static func encodeResponseFormat(_ format: LLMResponseFormat) -> ResponsesTextFormat {
        switch format {
        case .text:
            return ResponsesTextFormat(type: "text")
        case .jsonObject:
            return ResponsesTextFormat(type: "json_object")
        case .jsonSchema(let name, let schema, let strict):
            return ResponsesTextFormat(type: "json_schema", name: name, schema: schema, strict: strict)
        }
    }

    private static func encodeInputItems(from messages: [LLMMessage]) -> [ResponsesInputItem] {
        let systemText = LLMHTTPTransport.systemPromptText(for: messages)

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
        LLMHTTPTransport.parsedTools(from: tools).map { tool, parameters in
            ResponsesTool(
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
            timeoutInterval: 180
        )
    }

    public func makeStreamRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            path: "/responses",
            body: Self.requestBody(for: request, provider: provider, thinkingCache: thinkingCache),
            accept: "text/event-stream",
            attemptId: request.attemptId
        )
    }

    public func makeCompleteRequest(for request: LLMRequest) throws -> URLRequest {
        try makeRequest(
            path: "/responses",
            body: Self.requestBody(for: request, provider: provider, thinkingCache: thinkingCache),
            attemptId: request.attemptId
        )
    }

    public func makeModelsRequest() throws -> URLRequest {
        try makeRequest(
            path: "/models",
            base: provider.modelsBaseURL,
            method: "GET"
        )
    }

    // MARK: - 流式编解码

    fileprivate struct ResponsesToolCallAccumulator {
        private var order: [String] = []
        private var callIDToKey: [String: String] = [:]
        private var pending: [String: (callID: String, name: String, arguments: String)] = [:]

        mutating func applyOutputItem(
            id: String?,
            callID: String?,
            name: String?,
            arguments: String?,
            isDone: Bool
        ) {
            let key: String
            if let id, !id.isEmpty, pending[id] != nil {
                key = id
            } else if let callID, !callID.isEmpty, let mapped = callIDToKey[callID] {
                key = mapped
            } else {
                key = id ?? callID ?? UUID().uuidString
            }
            var entry = ensureEntry(for: key)
            if let cid = callID, !cid.isEmpty {
                entry.callID = cid
                callIDToKey[cid] = key
            }
            if let name, !name.isEmpty { entry.name = name }
            if let args = arguments, !args.isEmpty, (isDone || entry.arguments.isEmpty) {
                entry.arguments = args
            }
            pending[key] = entry
        }

        mutating func appendArguments(_ delta: String, itemID: String?) {
            let key = resolveKey(for: itemID)
            var entry = ensureEntry(for: key)
            entry.arguments += delta
            pending[key] = entry
        }

        mutating func replaceArguments(_ args: String, itemID: String?) {
            let key = resolveKey(for: itemID)
            var entry = ensureEntry(for: key)
            entry.arguments = args
            pending[key] = entry
        }

        func finalizedCalls() -> [LLMToolCall] {
            order.compactMap { key in
                guard let entry = pending[key], !entry.name.isEmpty else { return nil }
                let trimmedArgs = entry.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                return LLMToolCall(
                    id: entry.callID.isEmpty ? key : entry.callID,
                    functionName: entry.name,
                    arguments: trimmedArgs.isEmpty ? "{}" : entry.arguments
                )
            }
        }

        private func resolveKey(for itemID: String?) -> String {
            if let itemID, !itemID.isEmpty {
                if pending[itemID] != nil { return itemID }
                if let mapped = callIDToKey[itemID] { return mapped }
                return itemID
            }
            return order.last ?? "call_0"
        }

        private mutating func ensureEntry(
            for key: String
        ) -> (callID: String, name: String, arguments: String) {
            if let existing = pending[key] {
                return existing
            }
            order.append(key)
            return (callID: "", name: "", arguments: "")
        }
    }

    public struct StreamState {
        fileprivate var toolCalls = ResponsesToolCallAccumulator()
        fileprivate let decoder = JSONDecoder()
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
        guard let decoded = try? state.decoder.decode(ResponsesStreamEvent.self, from: payload) else {
            return false
        }
        try handleStreamEvent(
            decoded,
            eventName: event,
            collector: &collector,
            toolCalls: &state.toolCalls,
            continuation: continuation
        )
        return true
    }

    private func handleStreamEvent(
        _ event: ResponsesStreamEvent,
        eventName: String?,
        collector: inout LLMStreamCollector,
        toolCalls: inout ResponsesToolCallAccumulator,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        guard let eventType = event.type ?? eventName else { return }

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
            toolCalls.applyOutputItem(
                id: item.id,
                callID: item.call_id,
                name: item.name,
                arguments: item.arguments,
                isDone: eventType == "response.output_item.done"
            )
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
                collector.finishReason = reason == "max_output_tokens" ? "length" : reason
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

    // MARK: - 非流式解码

    public func decodeCompletion(from data: Data) throws -> LLMCompletionPayload {
        let root = try LLMHTTPTransport.decode(ResponsesPayload.self, from: data)
        if root.error != nil {
            throw LLMError.streamError(detail: root.errorDetail)
        }

        let extracted = Self.extractOutput(from: root)
        let usage = root.usage
        let rawReason = root.incomplete_details?.reason
        let finishReason = rawReason == "max_output_tokens" ? "length" : rawReason
        return LLMCompletionPayload(
            text: extracted.textParts.joined(),
            reasoning: extracted.reasoningParts.joined(),
            toolCalls: extracted.toolCalls,
            finishReason: finishReason,
            promptTokens: usage?.input_tokens,
            completionTokens: usage?.output_tokens,
            totalTokens: usage?.total_tokens,
            cachedTokens: usage?.input_tokens_details?.cached_tokens
        )
    }

    private static func extractOutput(
        from root: ResponsesPayload
    ) -> (textParts: [String], reasoningParts: [String], toolCalls: [LLMToolCall]) {
        var textParts: [String] = []
        var reasoningParts: [String] = []
        var toolCalls: [LLMToolCall] = []

        for item in root.output ?? [] {
            switch item.type {
            case "message":
                for part in item.content ?? [] {
                    guard part.type == "output_text" || part.type == "text",
                          let text = part.text, !text.isEmpty else { continue }
                    textParts.append(text)
                }
            case "reasoning":
                for part in (item.summary ?? []) + (item.content ?? []) {
                    guard let text = part.text, !text.isEmpty else { continue }
                    reasoningParts.append(text)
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
        return (textParts, reasoningParts, toolCalls)
    }

    public func decodeModels(from data: Data) throws -> ExtractedModelList {
        try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: data)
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
        var text: ResponsesTextConfig? = nil
    }

    private struct ResponsesTextConfig: Encodable {
        var format: ResponsesTextFormat
    }

    private struct ResponsesTextFormat: Encodable {
        var type: String
        var name: String? = nil
        var schema: JSONValue? = nil
        var strict: Bool? = nil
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
        let summary: [ResponsesOutputContent]?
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
