import CoreContextKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Google Gemini 原生 REST 纯编解码器。
///
/// 端点：`{base}/v1beta/models/{model}:streamGenerateContent?alt=sse`、
/// `{base}/v1beta/models/{model}:generateContent`、`{base}/v1beta/models`。
/// 鉴权：`x-goog-api-key: <key>`。
public struct GeminiClient: LLMWireCodec {
    private let baseURL: String
    private let apiKey: String
    public let provider: ProviderSetting

    public var probeFallbackModel: String? {
        ModelCatalog.latest(for: .gemini) ?? "gemini-4-neon"
    }
    public var probeMaxTokens: Int { 256 }
    public var emptyResponseDetail: String { "Gemini 未返回任何文本块" }
    public var requiresEndMarkerOnUndecodable: Bool { false }

    public init(
        baseURL: String,
        apiKey: String,
        provider: ProviderSetting
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.provider = provider
    }

    // MARK: - URL

    public static func normalizedBaseURL(_ raw: String) -> String {
        var b = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        if b.lowercased().hasSuffix("/v1beta") {
            b = String(b.dropLast("/v1beta".count))
        }
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    private func makeRequest(
        v1betaSubpath: String,
        body: Data?,
        accept: String = "application/json",
        attemptId: String? = nil
    ) throws -> URLRequest {
        let url = try LLMHTTPTransport.endpointURL(
            base: Self.normalizedBaseURL(baseURL),
            path: v1betaSubpath,
            versionPrefix: "/v1beta"
        )
        return LLMHTTPTransport.makeRequest(
            url: url,
            body: body,
            accept: accept,
            attemptId: attemptId,
            authHeader: apiKey.isEmpty ? nil : ("x-goog-api-key", apiKey),
            provider: provider
        )
    }

    public func makeStreamRequest(for request: LLMRequest) throws -> URLRequest {
        let encodedModel = request.model
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? request.model
        return try makeRequest(
            v1betaSubpath: "/models/\(encodedModel):streamGenerateContent?alt=sse",
            body: Self.requestBody(for: request, provider: provider),
            accept: "text/event-stream",
            attemptId: request.attemptId
        )
    }

    public func makeCompleteRequest(for request: LLMRequest) throws -> URLRequest {
        let encodedModel = request.model
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? request.model
        return try makeRequest(
            v1betaSubpath: "/models/\(encodedModel):generateContent",
            body: Self.requestBody(for: request, provider: provider),
            attemptId: request.attemptId
        )
    }

    public func makeModelsRequest() throws -> URLRequest {
        try makeRequest(v1betaSubpath: "/models", body: nil)
    }

    // MARK: - 请求体组装

    private static func systemPromptText(for request: LLMRequest) -> String {
        request.messages
            .filter { $0.role == .system }
            .map(\.content)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    private static func toolDeclarations(for request: LLMRequest) -> [GeminiFunctionDeclaration] {
        (request.tools ?? []).compactMap { tool in
            guard let parameters = JSONValue.parse(tool.parametersJSON) else { return nil }
            return GeminiFunctionDeclaration(
                name: tool.name,
                description: tool.description,
                parameters: parameters
            )
        }
    }

    public static func requestBody(
        for request: LLMRequest,
        provider: ProviderSetting
    ) -> Data {
        let systemText = systemPromptText(for: request)
        let declarations = toolDeclarations(for: request)

        var contents: [GeminiContent] = []
        var toolNamesByCallID: [String: String] = [:]
        for msg in request.messages where msg.role != .system {
            let role: String
            let messageParts: [GeminiPart]

            if msg.role == .tool {
                role = "user"
                let functionName = msg.toolCallID.flatMap { toolNamesByCallID[$0] } ?? "tool"
                messageParts = [.functionResponse(name: functionName, result: msg.content)]
            } else if msg.role == .assistant, let toolCalls = msg.toolCalls, !toolCalls.isEmpty {
                role = "model"
                var builtParts: [GeminiPart] = []
                if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    builtParts.append(.text(msg.content))
                }
                for call in toolCalls {
                    toolNamesByCallID[call.id] = call.functionName
                    let args = JSONValue.parse(call.arguments) ?? .object([:])
                    builtParts.append(.functionCall(name: call.functionName, args: args))
                }
                messageParts = builtParts
            } else {
                role = msg.role == .assistant ? "model" : "user"
                messageParts = [.text(msg.content)]
            }

            if let last = contents.last, last.role == role {
                var existingParts = last.parts
                if messageParts.count == 1,
                   case .text(let incomingText) = messageParts[0],
                   let lastIndex = existingParts.indices.last,
                   case .text(let previousText) = existingParts[lastIndex] {
                    existingParts[lastIndex] = .text(previousText + "\n\n" + incomingText)
                } else {
                    existingParts.append(contentsOf: messageParts)
                }
                contents[contents.count - 1].parts = existingParts
            } else {
                contents.append(GeminiContent(role: role, parts: messageParts))
            }
        }
        if contents.isEmpty {
            contents.append(GeminiContent(role: "user", parts: [.text(" ")]))
        }

        let resolved = request.resolveThinking(for: provider)
        var generationConfig = GeminiGenerationConfig(maxOutputTokens: max(1, request.maxTokens))
        if resolved.shouldSendTemperature {
            generationConfig.temperature = min(max(request.temperature, 0.0), 2.0)
        }
        if resolved.isEnabled {
            generationConfig.thinkingConfig = GeminiThinkingConfig(
                includeThoughts: true,
                thinkingLevel: resolved.geminiWireLevel
            )
        }
        switch request.responseFormat {
        case .jsonObject:
            generationConfig.responseMimeType = "application/json"
        case .jsonSchema(_, let schema, _):
            generationConfig.responseMimeType = "application/json"
            generationConfig.responseSchema = schema
        case .text, .none:
            break
        }

        var body = GeminiRequestBody(contents: contents, generationConfig: generationConfig)
        if !systemText.isEmpty {
            body.systemInstruction = GeminiSystemInstruction(parts: [.text(systemText)])
        }
        if !declarations.isEmpty {
            body.tools = [GeminiToolGroup(functionDeclarations: declarations)]
            if let toolName = request.toolChoiceName, !toolName.isEmpty {
                body.toolConfig = GeminiToolConfig(
                    functionCallingConfig: GeminiFunctionCallingConfig(
                        mode: "ANY",
                        allowedFunctionNames: [toolName]
                    )
                )
            }
        }

        return LLMWireJSON.encode(body)
    }

    // MARK: - 流式编解码

    public struct StreamState {
        fileprivate var collectedToolCalls: [LLMToolCall] = []
    }

    public func makeStreamState() -> StreamState {
        StreamState()
    }

    public func finalizedToolCalls(state: StreamState) -> [LLMToolCall] {
        state.collectedToolCalls
    }

    public func consumeStreamPayload(
        _ payload: Data,
        event: String?,
        state: inout StreamState,
        collector: inout LLMStreamCollector,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws -> Bool {
        guard let chunk = try? JSONDecoder().decode(GenerateResponse.self, from: payload) else {
            return false
        }
        try handleStreamChunk(
            chunk,
            collector: &collector,
            collectedToolCalls: &state.collectedToolCalls,
            continuation: continuation
        )
        return true
    }

    private func handleStreamChunk(
        _ chunk: GenerateResponse,
        collector: inout LLMStreamCollector,
        collectedToolCalls: inout [LLMToolCall],
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) throws {
        if let error = chunk.error {
            throw LLMError.streamError(detail: error.detail)
        }
        if let usage = chunk.usageMetadata {
            let completion = (usage.candidatesTokenCount ?? 0) + (usage.thoughtsTokenCount ?? 0)
            collector.noteUsage(
                prompt: usage.promptTokenCount,
                completion: completion > 0 ? completion : nil,
                total: usage.totalTokenCount,
                cached: usage.cachedContentTokenCount
            )
        }
        guard let candidate = chunk.candidates?.first else { return }
        if let rawReason = candidate.finishReason, !rawReason.isEmpty {
            collector.finishReason = Self.normalizedFinishReason(rawReason)
        }
        for part in candidate.content?.parts ?? [] {
            if let fc = part.functionCall {
                let args: String
                if let value = fc.args, value != .null {
                    args = value.jsonString()
                } else {
                    args = "{}"
                }
                collectedToolCalls.append(
                    LLMToolCall(
                        id: UUID().uuidString,
                        functionName: fc.name,
                        arguments: args
                    )
                )
                collector.noteEmitted()
            }
            guard let text = part.text, !text.isEmpty else { continue }
            if part.thought == true {
                collector.emitReasoning(text, continuation: continuation)
            } else {
                collector.emitProse(text, continuation: continuation)
            }
        }
    }

    // MARK: - 非流式解码

    public func decodeCompletion(from data: Data) throws -> LLMCompletionPayload {
        let decoded = try LLMHTTPTransport.decode(GenerateResponse.self, from: data)
        if let error = decoded.error {
            throw LLMError.streamError(detail: error.detail)
        }
        let parts = decoded.candidates?.first?.content?.parts ?? []
        let outputText = parts.filter { $0.thought != true }.compactMap(\.text).joined()
        let reasoningText = parts.filter { $0.thought == true }.compactMap(\.text).joined()
        let toolCalls: [LLMToolCall] = parts.compactMap { part in
            guard let fc = part.functionCall else { return nil }
            let args: String
            if let value = fc.args, value != .null {
                args = value.jsonString()
            } else {
                args = "{}"
            }
            return LLMToolCall(id: "", functionName: fc.name, arguments: args)
        }
        let usage = decoded.usageMetadata
        let promptTokens = usage?.promptTokenCount ?? 0
        let completionTokens = (usage?.candidatesTokenCount ?? 0) + (usage?.thoughtsTokenCount ?? 0)
        let totalTokens = usage?.totalTokenCount ?? 0
        let finishReason = decoded.candidates?.first?.finishReason.map {
            Self.normalizedFinishReason($0)
        }
        return LLMCompletionPayload(
            text: outputText,
            reasoning: reasoningText,
            toolCalls: toolCalls,
            finishReason: finishReason,
            promptTokens: promptTokens > 0 ? promptTokens : nil,
            completionTokens: completionTokens > 0 ? completionTokens : nil,
            totalTokens: totalTokens > 0 ? totalTokens : nil,
            cachedTokens: usage?.cachedContentTokenCount
        )
    }

    public func decodeModels(from data: Data) throws -> [String] {
        try RemoteModelMetadataExtractor.parseGeminiModels(
            from: data,
            providerID: provider.id
        )
    }

    private static func normalizedFinishReason(_ raw: String) -> String {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper == "MAX_TOKENS" { return "length" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - 响应结构

    private struct GeminiRequestBody: Encodable {
        var contents: [GeminiContent]
        var generationConfig: GeminiGenerationConfig
        var systemInstruction: GeminiSystemInstruction? = nil
        var tools: [GeminiToolGroup]? = nil
        var toolConfig: GeminiToolConfig? = nil
    }

    private struct GeminiContent: Encodable {
        var role: String
        var parts: [GeminiPart]
    }

    private enum GeminiPart: Encodable {
        case text(String)
        case functionCall(name: String, args: JSONValue)
        case functionResponse(name: String, result: String)

        private enum CodingKeys: String, CodingKey {
            case text, functionCall, functionResponse
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode(text, forKey: .text)
            case .functionCall(let name, let args):
                try container.encode(
                    GeminiFunctionCall(name: name, args: args),
                    forKey: .functionCall
                )
            case .functionResponse(let name, let result):
                try container.encode(
                    GeminiFunctionResponse(
                        name: name,
                        response: GeminiFunctionResponseBody(result: result)
                    ),
                    forKey: .functionResponse
                )
            }
        }
    }

    private struct GeminiFunctionCall: Encodable {
        var name: String
        var args: JSONValue
    }

    private struct GeminiFunctionResponse: Encodable {
        var name: String
        var response: GeminiFunctionResponseBody
    }

    private struct GeminiFunctionResponseBody: Encodable {
        var result: String
    }

    private struct GeminiGenerationConfig: Encodable {
        var maxOutputTokens: Int
        var temperature: Double? = nil
        var thinkingConfig: GeminiThinkingConfig? = nil
        var responseMimeType: String? = nil
        var responseSchema: JSONValue? = nil
    }

    private struct GeminiThinkingConfig: Encodable {
        var includeThoughts: Bool
        var thinkingLevel: String
    }

    private struct GeminiSystemInstruction: Encodable {
        var parts: [GeminiPart]
    }

    private struct GeminiToolGroup: Encodable {
        var functionDeclarations: [GeminiFunctionDeclaration]
    }

    private struct GeminiFunctionDeclaration: Encodable {
        var name: String
        var description: String
        var parameters: JSONValue
    }

    private struct GeminiToolConfig: Encodable {
        var functionCallingConfig: GeminiFunctionCallingConfig
    }

    private struct GeminiFunctionCallingConfig: Encodable {
        var mode: String
        var allowedFunctionNames: [String]
    }

    private struct GenerateResponse: Decodable {
        struct UsageMetadata: Decodable {
            let promptTokenCount: Int?
            let candidatesTokenCount: Int?
            let thoughtsTokenCount: Int?
            let totalTokenCount: Int?
            let cachedContentTokenCount: Int?
        }

        let candidates: [Candidate]?
        let usageMetadata: UsageMetadata?
        let error: APIError?

        struct Candidate: Decodable {
            let content: Content?
            let finishReason: String?
        }

        struct Content: Decodable {
            let parts: [Part]?
        }

        struct Part: Decodable {
            let text: String?
            let thought: Bool?
            let functionCall: FunctionCall?
        }

        struct FunctionCall: Decodable {
            let name: String
            let args: JSONValue?
        }

        struct APIError: Decodable {
            let message: String?
            let status: String?
            var detail: String { message ?? status ?? "未知 Gemini 错误" }
        }
    }
}
