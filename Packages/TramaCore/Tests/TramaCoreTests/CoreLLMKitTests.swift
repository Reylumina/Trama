import CoreContextKit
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

    @Test("预设域名反推严格匹配 host 与 OpenCode /go 路径")
    func presetHostMatching() {
        #expect(OpenAICompatiblePreset.match(baseURL: "https://api.kimi.com/coding/v1") == .custom)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://api.moonshot.cn/v1") == .kimi)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://open.bigmodel.cn/api/paas/v4") == .zai)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://opencode.ai/zen/go/v1") == .openCodeGo)
        #expect(OpenAICompatiblePreset.match(baseURL: "https://opencode.ai/zen/v1") == .custom)
    }

    @Test("Gemini 域名规范化、默认模型与思考温度策略")
    func geminiProtocolAndNormalization() throws {
        #expect(GeminiClient.normalizedBaseURL("https://generativelanguage.googleapis.com/v1beta/") == "https://generativelanguage.googleapis.com")
        #expect(ProviderKind.gemini.defaultBaseURL == "https://generativelanguage.googleapis.com")
        #expect(ModelCatalog.latest(for: .gemini) == "gemini-4-carbon")

        let provider = ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .high)
        let withThinking = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句"), .assistant("回复")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048
                ),
                provider: provider
            )
        )
        #expect(withThinking["systemInstruction"] != nil)
        #expect(withThinking["cachedContent"] == nil)
        #expect(withThinking["generationConfig"]?["temperature"] == nil)
        #expect(withThinking["generationConfig"]?["thinkingConfig"] != nil)

        let withoutThinking = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048,
                    omitThinking: true
                ),
                provider: provider
            )
        )
        #expect(withoutThinking["generationConfig"]?["temperature"] != nil)
        #expect(withoutThinking["generationConfig"]?["thinkingConfig"] == nil)
    }

    @Test("Responses developer 前缀与 Anthropic 512/1h 缓存断点协议")
    func flagshipKVCacheProtocol() throws {
        let responsesProvider = ProviderSetting(
            kind: .openAICompatible,
            model: "gpt-6.2",
            wireProtocol: .responses
        )
        let responsesBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(
                for: LLMRequest(
                    model: "gpt-6.2",
                    messages: [.system("STATIC_SYSTEM_PREFIX"), .user("question")],
                    stream: false,
                    temperature: 0.4,
                    maxTokens: 256,
                    ephemeralTailInstruction: "TAIL_INSTRUCTION",
                    promptCacheKey: "trama-book-fixed"
                ),
                provider: responsesProvider
            )
        )
        let firstInput = responsesBody["input"]?.arrayValue?.first
        #expect(firstInput?["role"]?.stringValue == "developer")
        #expect(firstInput?["content"]?.arrayValue?.first?["text"]?.stringValue == "STATIC_SYSTEM_PREFIX")
        #expect(responsesBody["instructions"]?.stringValue == "TAIL_INSTRUCTION")
        #expect(responsesBody["prompt_cache_key"]?.stringValue == "trama-book-fixed")

        let plainResponses = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(
                for: LLMRequest(model: "gpt-6.2", messages: [.system("STATIC_ONLY"), .user("hello")], stream: false),
                provider: responsesProvider
            )
        )
        #expect(plainResponses["instructions"] == nil)

        let longSystem = String(repeating: "雨", count: 520)
        #expect(AnthropicClient.minimumCacheTokens == 512)
        #expect(TokenEstimator.estimate(longSystem) >= 512)
        #expect(TokenEstimator.estimate(longSystem) < 1024)

        let anthropicBody = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(
                for: LLMRequest(
                    model: "claude-opus-5-5",
                    messages: [.system(longSystem), .user("后续")],
                    stream: false,
                    extendedCacheTTL: true
                ),
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-5")
            )
        )
        let cacheControl = anthropicBody["system"]?.arrayValue?.first?["cache_control"]
        #expect(cacheControl?["type"]?.stringValue == "ephemeral")
        #expect(cacheControl?["ttl"]?.stringValue == "1h")
    }

    @Test("ThinkingLevel 7 级枚举顺序稳定")
    func thinkingLevelCases() {
        #expect(ThinkingLevel.allCases == [.off, .minimal, .low, .medium, .high, .xhigh, .max])
    }

    @Test("ModelThinkingCache 按服务商整包替换、跨服务商隔离并原子落盘重载")
    func modelThinkingCachePersistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-thinking-cache-\(UUID().uuidString)")
        let cacheURL = directory.appendingPathComponent("trama_model_thinking_specs.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let cache = ModelThinkingCache(fileURL: cacheURL)
        let current = RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high], canDisable: true)
        let retired = RemoteThinkingSpec(supportsReasoning: false, levels: nil, canDisable: nil)
        let other = RemoteThinkingSpec(supportsReasoning: true, levels: [.medium], canDisable: false)

        cache.recordBatch(providerID: "provider-a", specs: ["old-model": retired, "drop-model": retired])
        cache.record(providerID: "provider-a", model: "kept-model", spec: current)
        cache.recordBatch(providerID: "provider-b", specs: ["other-model": other])
        #expect(cache.spec(providerID: "provider-a", model: "old-model") == retired)
        #expect(cache.spec(providerID: "provider-a", model: "kept-model") == current)

        cache.recordBatch(providerID: "provider-a", specs: ["new-model": current])
        #expect(cache.spec(providerID: "provider-a", model: "new-model") == current)
        #expect(cache.spec(providerID: "provider-a", model: "old-model") == nil)
        #expect(cache.spec(providerID: "provider-a", model: "drop-model") == nil)
        #expect(cache.spec(providerID: "provider-a", model: "kept-model") == nil)
        #expect(cache.spec(providerID: "provider-b", model: "other-model") == other)
        #expect(cache.hasCachedSpecs(providerID: "provider-b"))

        let expected: [String: RemoteThinkingSpec] = [
            "provider-a|new-model": current,
            "provider-b|other-model": other,
        ]
        let deadline = Date().addingTimeInterval(3)
        var persisted = false
        while Date() < deadline {
            if let data = try? Data(contentsOf: cacheURL),
               let decoded = try? JSONDecoder().decode([String: RemoteThinkingSpec].self, from: data),
               decoded == expected {
                persisted = true
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(persisted)

        let reloaded = ModelThinkingCache(fileURL: cacheURL)
        #expect(reloaded.spec(providerID: "provider-a", model: "new-model") == current)
        #expect(reloaded.spec(providerID: "provider-a", model: "old-model") == nil)
        #expect(reloaded.spec(providerID: "provider-b", model: "other-model") == other)
    }
}
