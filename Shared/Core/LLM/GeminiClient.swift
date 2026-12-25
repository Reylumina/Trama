import CoreContextKit
import CoreModelKit
import Foundation

/// Google Gemini 原生 REST 客户端。
///
/// 端点：`{base}/v1beta/models/{model}:streamGenerateContent?alt=sse`、
/// `{base}/v1beta/models/{model}:generateContent`、`{base}/v1beta/models`。
/// 鉴权：`x-goog-api-key: <key>`。
final class GeminiClient: LLMClient {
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
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.provider = provider
        self.onUsage = onUsage
    }

    // MARK: - URL

    static func normalizedBaseURL(_ raw: String) -> String {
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
            authHeader: apiKey.isEmpty ? nil : ("x-goog-api-key", apiKey)
        )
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

    static func requestBody(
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
        if !resolved.isEnabled {
            generationConfig.temperature = min(max(request.temperature, 0.0), 2.0)
        }
        if resolved.isEnabled {
            generationConfig.thinkingConfig = GeminiThinkingConfig(
                includeThoughts: true,
                thinkingLevel: resolved.geminiWireLevel
            )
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
            let encodedModel = req.model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? req.model
            let urlRequest = try makeRequest(
                v1betaSubpath: "/models/\(encodedModel):streamGenerateContent?alt=sse",
                body: Self.requestBody(for: req, provider: provider),
                accept: "text/event-stream",
                attemptId: req.attemptId
            )
            let bytes = try await LLMHTTPTransport.openBytes(urlRequest, session: session)
            try await consumeStream(bytes, request: req, continuation: continuation)
        }
    }

    private func consumeStream(
        _ bytes: URLSession.AsyncBytes,
        request: LLMRequest,
        continuation: AsyncThrowingStream<LLMStreamEvent, Error>.Continuation
    ) async throws {
        var collector = LLMStreamCollector(startsInsideThink: false)
        var collectedToolCalls: [LLMToolCall] = []
        let decoder = JSONDecoder()
        defer {
            collector.reportUsageIfNeeded(
                providerKind: provider.kind.rawValue,
                request: request,
                pendingToolCalls: collectedToolCalls,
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
                      let chunk = autoreleasepool(invoking: { try? decoder.decode(GenerateResponse.self, from: data) }) else {
                    collector.noteUndecodableLine()
                    continue
                }
                try handleStreamChunk(
                    chunk,
                    collector: &collector,
                    collectedToolCalls: &collectedToolCalls,
                    continuation: continuation
                )
            }
            if collector.sawDone { break }
        }

        try collector.finishStream(
            continuation: continuation,
            pendingToolCalls: collectedToolCalls,
            requireDoneOrReasonOnUndecodable: false
        )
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
            collector.finishReason = rawReason == "MAX_TOKENS" ? "length" : rawReason.lowercased()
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

    // MARK: - 非流式

    func complete(_ request: LLMRequest) async throws -> String {
        let response = try await sendGenerateContent(request)
        if request.failOnLength, response.candidates?.first?.finishReason == "MAX_TOKENS" {
            throw LLMError.truncated(detail: "finish_reason=MAX_TOKENS")
        }
        let parts = response.candidates?.first?.content?.parts ?? []
        let thoughtText = parts.filter { $0.thought == true }.compactMap(\.text).joined()
        let rawText = parts.filter { $0.thought != true }.compactMap(\.text).joined()
        let split = ThinkTagStreamSplitter.stripThinkTags(from: rawText, startsInsideThink: false)
        let text = split.prose
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let reasoning = thoughtText + split.reasoning
            if !reasoning.isEmpty {
                throw LLMError.emptyResponse(detail: "仅返回思考内容（\(reasoning.count) 字），正文为空。")
            }
            throw LLMError.emptyResponse(detail: "Gemini 未返回任何文本块")
        }
        return text
    }

    private func sendGenerateContent(_ request: LLMRequest) async throws -> GenerateResponse {
        var req = request
        req.stream = false
        let encodedModel = req.model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? req.model
        let urlRequest = try makeRequest(
            v1betaSubpath: "/models/\(encodedModel):generateContent",
            body: Self.requestBody(for: req, provider: provider)
        )
        let data = try await performData(urlRequest)
        let decoded: GenerateResponse
        do {
            decoded = try JSONDecoder().decode(GenerateResponse.self, from: data)
        } catch {
            throw LLMError.decoding(error.localizedDescription)
        }
        if let error = decoded.error {
            throw LLMError.streamError(detail: error.detail)
        }
        let u = decoded.usageMetadata
        let promptTokens = u?.promptTokenCount ?? 0
        let completionTokens = (u?.candidatesTokenCount ?? 0) + (u?.thoughtsTokenCount ?? 0)
        let totalTokens = u?.totalTokenCount ?? 0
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
        let hasPayload = !outputText.isEmpty
            || !reasoningText.isEmpty
            || !toolCalls.isEmpty
            || totalTokens > 0
            || promptTokens > 0
            || completionTokens > 0
        LLMTokenUsage.recordAndReport(
            providerKind: provider.kind.rawValue,
            reportedPrompt: promptTokens,
            reportedCompletion: completionTokens,
            reportedTotal: totalTokens,
            reportedCached: u?.cachedContentTokenCount ?? 0,
            request: req,
            outputText: outputText,
            reasoningText: reasoningText,
            toolCalls: toolCalls,
            emittedAnything: hasPayload,
            onUsage: onUsage
        )
        return decoded
    }

    // MARK: - 模型列表与连通性测试

    func listModels() async throws -> [String] {
        let urlRequest = try makeRequest(v1betaSubpath: "/models", body: nil)
        let data = try await performData(urlRequest)
        return try RemoteModelMetadataExtractor.parseGeminiModels(from: data, providerID: provider.id)
    }

    func testConnection() async throws {
        try await probeConnection(
            provider: provider,
            fallbackModel: ModelCatalog.latest(for: .gemini) ?? "gemini-4-carbon",
            maxTokens: 256
        )
    }

    private func performData(_ urlRequest: URLRequest) async throws -> Data {
        try await LLMHTTPTransport.performData(urlRequest, session: session).0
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
