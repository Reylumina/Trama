import CoreLLMKit
import CoreModelKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

private actor MockLLMHTTPExecutor: LLMHTTPExecutor {
    struct StubResponse: Sendable {
        let status: Int
        let body: Data
    }

    private var queue: [StubResponse]
    private(set) var recordedRequests: [URLRequest] = []

    init(responses: [StubResponse]) {
        self.queue = responses
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        let next = queue.isEmpty
            ? StubResponse(status: 500, body: Data("unexpected".utf8))
            : queue.removeFirst()
        let url = request.url ?? URL(string: "https://example.test")!
        let http = HTTPURLResponse(
            url: url,
            statusCode: next.status,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (next.body, http)
    }

    func bytes(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<UInt8, Error>, HTTPURLResponse) {
        let (data, http) = try await data(for: request)
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            for byte in data {
                continuation.yield(byte)
            }
            continuation.finish()
        }
        return (stream, http)
    }
}

@Suite("CoreLLMKitTests")
struct CoreLLMKitTests {

    @Test("SSE 多行帧解析、event 识别、注释跳过与尾部 flush")
    func sseFrameParsing() {
        var parser = LLMHTTPTransport.SSEFrameParser()
        #expect(parser.consume(": keepalive") == nil)
        #expect(parser.consume("event: content_block_delta") == nil)
        #expect(parser.consume("data: {\"line\":1,") == nil)
        #expect(parser.consume("data: \"ok\":true}\r") == nil)

        let frame = parser.consume("")
        #expect(frame == LLMHTTPTransport.SSEFrame(
            event: "content_block_delta",
            data: "{\"line\":1,\n\"ok\":true}"
        ))

        #expect(parser.consume("data: trailing") == nil)
        #expect(parser.finish() == LLMHTTPTransport.SSEFrame(event: nil, data: "trailing"))
        #expect(parser.finish() == nil)
    }

    @Test("mock LLMHTTPExecutor 验证 400 stream_options / tools / thinking 降级重试")
    func fallbackRetriesWithMockExecutor() async throws {
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://mock.example/v1",
            model: "test-model",
            thinkingLevel: .high
        )
        let executor = MockLLMHTTPExecutor(responses: [
            .init(status: 400, body: Data("{\"error\":\"unsupported parameter stream_options\"}".utf8)),
            .init(status: 400, body: Data("{\"error\":\"tools are not supported by this model\"}".utf8)),
            .init(status: 400, body: Data("{\"error\":\"unsupported reasoning effort\"}".utf8)),
            .init(status: 200, body: Data("data: {\"choices\":[{\"delta\":{\"content\":\"成功\"}}]}\n\ndata: [DONE]\n\n".utf8)),
        ])
        let codec = OpenAICompatibleClient(
            baseURL: provider.wireBaseURL,
            apiKey: "sk-test",
            provider: provider
        )
        let client = LLMTransportClient(codec: codec, executor: executor)
        let request = LLMRequest(
            model: "test-model",
            messages: [.user("hello")],
            stream: true,
            tools: [
                LLMToolDefinition(
                    name: "ping",
                    description: "ping",
                    parametersJSON: "{\"type\":\"object\"}"
                )
            ]
        )

        var text = ""
        for try await event in client.stream(request) {
            if case .delta(let chunk) = event {
                text += chunk
            }
        }
        #expect(text == "成功")
        let recorded = await executor.recordedRequests
        #expect(recorded.count == 4)
    }

    @Test("仅返回思考内容且正文为空时抛出 emptyResponse")
    func reasoningOnlyErrorDetection() async throws {
        let provider = ProviderSetting(
            kind: .deepseek,
            baseURL: "https://api.deepseek.com",
            model: "deepseek-flash"
        )
        let payload = """
        {"choices":[{"message":{"content":"","reasoning_content":"先想一下细节"},"finish_reason":"stop"}]}
        """
        let executor = MockLLMHTTPExecutor(responses: [
            .init(status: 200, body: Data(payload.utf8)),
        ])
        let client = LLMTransportClient(
            codec: OpenAICompatibleClient(
                baseURL: provider.wireBaseURL,
                apiKey: "sk-test",
                provider: provider
            ),
            executor: executor
        )
        await #expect(throws: LLMError.self) {
            _ = try await client.complete(
                LLMRequest(model: "deepseek-flash", messages: [.user("hi")], stream: false)
            )
        }
    }

    @Test("OpenAI / Responses / Anthropic / Gemini 请求编码与响应解码")
    func multiProtocolWireCodecs() throws {
        // OpenAI Chat
        let oaiProvider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-luna",
            preset: .openAI
        )
        let oaiReq = LLMRequest(
            model: "gpt-6-luna",
            messages: [.system("sys"), .user("hello")],
            stream: false,
            maxTokens: 128
        )
        let oaiBody = try JSONDecoder().decode(JSONValue.self, from: OpenAICompatibleClient.requestBody(for: oaiReq, provider: oaiProvider))
        #expect(oaiBody["model"]?.stringValue == "gpt-6-luna")
        let oaiCodec = OpenAICompatibleClient(baseURL: oaiProvider.wireBaseURL, apiKey: "k", provider: oaiProvider)
        let oaiDecoded = try oaiCodec.decodeCompletion(from: Data("""
        {"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}
        """.utf8))
        #expect(oaiDecoded.text == "ok")
        #expect(oaiDecoded.promptTokens == 10)

        // OpenAI Responses
        let respProvider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-luna",
            preset: .openAI,
            wireProtocol: .responses
        )
        let respBody = try JSONDecoder().decode(JSONValue.self, from: OpenAIResponsesClient.requestBody(for: oaiReq, provider: respProvider))
        #expect(respBody["store"]?.boolValue == false)
        let respCodec = OpenAIResponsesClient(baseURL: respProvider.wireBaseURL, apiKey: "k", provider: respProvider)
        let respDecoded = try respCodec.decodeCompletion(from: Data("""
        {"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"resp-ok"}]}],"usage":{"input_tokens":8,"output_tokens":4,"total_tokens":12}}
        """.utf8))
        #expect(respDecoded.text == "resp-ok")
        #expect(respDecoded.totalTokens == 12)

        // Anthropic
        let anthProvider = ProviderSetting(
            kind: .anthropic,
            baseURL: "https://api.anthropic.com",
            model: "claude-opus-5-5"
        )
        let anthReq = LLMRequest(
            model: "claude-opus-5-5",
            messages: [.system("sys"), .user("hello")],
            stream: false,
            maxTokens: 128
        )
        let anthBody = try JSONDecoder().decode(JSONValue.self, from: AnthropicClient.requestBody(for: anthReq, provider: anthProvider))
        #expect(anthBody["model"]?.stringValue == "claude-opus-5-5")
        let anthCodec = AnthropicClient(baseURL: anthProvider.wireBaseURL, apiKey: "k", provider: anthProvider)
        let anthDecoded = try anthCodec.decodeCompletion(from: Data("""
        {"content":[{"type":"text","text":"claude-ok"}],"stop_reason":"max_tokens","usage":{"input_tokens":6,"output_tokens":3}}
        """.utf8))
        #expect(anthDecoded.text == "claude-ok")
        #expect(anthDecoded.finishReason == "length")

        // Gemini
        let gemProvider = ProviderSetting(
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-4-carbon"
        )
        let gemBody = try JSONDecoder().decode(JSONValue.self, from: GeminiClient.requestBody(for: oaiReq, provider: gemProvider))
        #expect(gemBody["systemInstruction"] != nil)
        let gemCodec = GeminiClient(baseURL: gemProvider.wireBaseURL, apiKey: "k", provider: gemProvider)
        let gemDecoded = try gemCodec.decodeCompletion(from: Data("""
        {"candidates":[{"content":{"parts":[{"text":"gem-ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":2,"totalTokenCount":9}}
        """.utf8))
        #expect(gemDecoded.text == "gem-ok")
        #expect(gemDecoded.totalTokens == 9)
    }

    @Test("ProviderSession 默认内存存储可按 providerID 稳定复用")
    func providerSessionInMemory() {
        let store = InMemoryProviderSessionStore()
        let first = ProviderSession.identifier(for: "p-1", store: store)
        let second = ProviderSession.identifier(for: "p-1", store: store)
        let other = ProviderSession.identifier(for: "p-2", store: store)
        #expect(!first.isEmpty)
        #expect(first == second)
        #expect(first != other)
    }
}
