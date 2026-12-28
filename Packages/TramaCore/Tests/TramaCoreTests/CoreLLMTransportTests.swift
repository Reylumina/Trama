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
        let url = try #require(request.url ?? URL(string: "https://example.test"))
        let http = try #require(
            HTTPURLResponse(
                url: url,
                statusCode: next.status,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )
        )
        return (next.body, http)
    }

    func bytes(
        for request: URLRequest
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let (data, http) = try await data(for: request)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return (stream, http)
    }
}

@Suite("CoreLLMKit 传输层与重试", .tags(.llm))
struct CoreLLMTransportTests {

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

    @Test("ByteLineDecoder 处理跨 chunk 的 CRLF、空行、无尾换行与 UTF-8 多字节边界")
    func byteLineDecoderChunkBoundaries() {
        var decoder = ByteLineDecoder()
        let text = "第一行\r\n\r\n第二行\n尾行"
        var lines: [String] = []
        for byte in text.utf8 {
            lines.append(contentsOf: decoder.push(Data([byte])))
        }
        #expect(lines == ["第一行", "", "第二行"])
        #expect(decoder.finish() == "尾行")
        #expect(decoder.finish() == nil)

        var splitDecoder = ByteLineDecoder()
        #expect(splitDecoder.push(Data("abc\r".utf8)).isEmpty)
        #expect(splitDecoder.push(Data("\ndef".utf8)) == ["abc"])
        #expect(splitDecoder.finish() == "def")

        var emptyDecoder = ByteLineDecoder()
        #expect(emptyDecoder.push(Data()) == [])
        #expect(emptyDecoder.finish() == nil)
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
        let client = LLMTransportClient(codec: codec, environment: .inMemory(executor: executor))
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
        #expect(recorded.first?.timeoutInterval == 180)
        #expect(recorded.first?.value(forHTTPHeaderField: "X-Session-Affinity") != nil)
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
            environment: .inMemory(executor: executor)
        )
        await #expect {
            _ = try await client.complete(
                LLMRequest(model: "deepseek-flash", messages: [.user("hi")], stream: false)
            )
        } throws: { error in
            if case LLMError.emptyResponse = error { return true }
            return false
        }
    }

    @Test("LLMHTTPTransport.drain 按 errorDrainLimitBytes 截断超长错误体")
    func transportDrainTruncatesOversizedBody() async throws {
        let oversized = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data(repeating: 0x41, count: 10_000))
            continuation.yield(Data(repeating: 0x42, count: 10_000))
            continuation.finish()
        }
        let drained = try await LLMHTTPTransport.drain(oversized)
        #expect(drained.utf8.count == LLMHTTPTransport.errorDrainLimitBytes)
    }

    @Test(
        "isUnsupportedReasoning 分类 4xx 思考参数错误",
        arguments: [
            (400, "Unsupported parameter: reasoning_effort", true),
            (422, "unknown field enable_thinking", true),
            (400, "reasoning is mandatory", true),
            (400, "推理不可关闭", true),
            (500, "reasoning is mandatory", false),
            (400, "invalid model", false),
        ]
    )
    func unsupportedReasoningClassification(status: Int, body: String, expected: Bool) {
        #expect(LLMHTTPTransport.isUnsupportedReasoning(status: status, body: body) == expected)
    }

    @Test(
        "AnthropicClient.isUnsupportedThinking 分类 4xx 思考参数错误",
        arguments: [
            (400, "output_config is invalid", true),
            (400, "thinking.type not supported", true),
            (401, "thinking", false),
            (400, "invalid model", false),
        ]
    )
    func anthropicUnsupportedThinkingClassification(status: Int, body: String, expected: Bool) {
        #expect(AnthropicClient.isUnsupportedThinking(status: status, body: body) == expected)
    }

    @Test("decodeCompletion 将 JSON 错误块映射为 streamError")
    func decodeCompletionMapsErrorPayload() {
        let errorJSON = #"{"error":{"message":"rate limit exceeded","type":"rate_limit"}}"#
        let codec = OpenAICompatibleClient(
            baseURL: "https://mock.example/v1",
            apiKey: "sk-test",
            provider: ProviderSetting(kind: .openAICompatible, baseURL: "https://mock.example/v1", model: "m")
        )
        #expect {
            _ = try codec.decodeCompletion(from: Data(errorJSON.utf8))
        } throws: { error in
            guard case let LLMError.streamError(detail) = error else { return false }
            return detail == "rate_limit：rate limit exceeded"
        }
        #expect(LLMError.streamError(detail: "x").localizedDescription == "生成中断：x")
    }

    @Test("openBytes 将 URLError(.cancelled) 归一化为 LLMError.cancelled")
    func openBytesNormalizesCancellation() async throws {
        struct CancellingExecutor: LLMHTTPExecutor {
            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                throw URLError(.cancelled)
            }
            func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
                throw URLError(.cancelled)
            }
        }
        let url = try #require(URL(string: "https://mock.example/v1/chat/completions"))
        let req = URLRequest(url: url)
        await #expect {
            _ = try await LLMHTTPTransport.openBytes(req, executor: CancellingExecutor())
        } throws: { error in
            if case LLMError.cancelled = error { return true }
            return false
        }
    }

    @Test("listModels 将解析出的模型能力与上下文窗口写入注入的 thinkingCache")
    func listModelsRecordsIntoInjectedCache() async throws {
        let (cache, dir, _) = try TestHelpers.makeIsolatedThinkingCache(prefix: "list-models-cache")
        defer { try? FileManager.default.removeItem(at: dir) }

        let body = Data(#"{"data":[{"id":"m-1","context_length":262144,"thinking_levels":["low","high"]}]}"#.utf8)
        let executor = MockLLMHTTPExecutor(responses: [.init(status: 200, body: body)])
        let provider = ProviderSetting(id: "di-p", kind: .openAICompatible, baseURL: "https://mock.example/v1", model: "m-1")
        let client = LLMTransportClient(
            codec: OpenAICompatibleClient(baseURL: provider.wireBaseURL, apiKey: "sk-test", provider: provider),
            environment: .inMemory(executor: executor, thinkingCache: cache)
        )
        let ids = try await client.listModels()
        #expect(ids == ["m-1"])
        #expect(cache.contextWindow(providerID: "di-p", model: "m-1") == 262_144)
        #expect(cache.spec(providerID: "di-p", model: "m-1") == RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high]))
        await cache.flush()
    }

    @Test("工具请求省略思考时保留 tools / parallel_tool_calls / max_tokens")
    func toolRequestOmitThinking() throws {
        let sampleTool = LLMToolDefinition(
            name: "grep_manuscript",
            description: "测试工具",
            parametersJSON: #"{"type":"object","properties":{}}"#
        )
        let req = LLMRequest(
            model: "deepseek-flash",
            messages: [.user("林昭收剑入鞘")],
            stream: false,
            temperature: 0.2,
            maxTokens: 8_192,
            tools: [sampleTool],
            toolChoiceName: "grep_manuscript",
            parallelToolCalls: false,
            omitThinking: true
        )
        let first = try TestHelpers.decodeJSONObject(
            OpenAICompatibleClient.requestBody(
                for: req,
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-flash", thinkingLevel: .high)
            )
        )
        #expect(first["thinking"] == nil)
        #expect(first["parallel_tool_calls"]?.boolValue == false)
        #expect(first["max_tokens"]?.intValue == 8_192)
        #expect(first["tools"]?.arrayValue?.count == 1)
    }

    @Test(
        "LLM 取消错误三形状归一化，超时不被误判为取消",
        arguments: [
            (CancellationError() as any Error, true),
            (LLMError.cancelled as any Error, true),
            (URLError(.cancelled) as any Error, true),
            (URLError(.timedOut) as any Error, false),
        ]
    )
    func cancellationShapeNormalization(error: any Error, expected: Bool) {
        #expect(error.isLLMCancellation == expected)
    }

    @Test("LLMTokenUsage 服务端回报优先、部分补齐、回退估算与零产出不计费")
    func tokenUsageResolution() {
        let req = LLMRequest(
            model: "deepseek-flash",
            messages: [.system("你是小说续写助手"), .user("请继续写下一段")],
            stream: true,
            temperature: 0.7,
            maxTokens: 1024,
            thinkingIntent: .atLeast(.high)
        )
        let reported = LLMTokenUsage.resolveRecord(
            reportedPrompt: 320,
            reportedCompletion: 180,
            reportedTotal: 500,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "先描写推门动作",
            toolCalls: [],
            emittedAnything: true
        ).totalTokens
        #expect(reported == 500)

        let partial = LLMTokenUsage.resolveRecord(
            reportedPrompt: 320,
            reportedCompletion: 0,
            reportedTotal: nil,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "先描写推门动作",
            toolCalls: [],
            emittedAnything: true
        ).totalTokens
        #expect(partial == 320 + TokenEstimator.estimate("少年推开木门。\n先描写推门动作"))

        let fallback = LLMTokenUsage.resolveRecord(
            reportedPrompt: nil,
            reportedCompletion: nil,
            reportedTotal: nil,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "",
            toolCalls: [],
            emittedAnything: true
        ).totalTokens
        #expect(fallback > 15)

        let notEmitted = LLMTokenUsage.resolveRecord(
            reportedPrompt: nil,
            reportedCompletion: nil,
            reportedTotal: nil,
            request: req,
            outputText: "",
            reasoningText: "",
            toolCalls: [],
            emittedAnything: false
        ).totalTokens
        #expect(notEmitted == 0)
    }
}
