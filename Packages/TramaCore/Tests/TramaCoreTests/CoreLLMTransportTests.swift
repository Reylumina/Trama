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

    @Test("LLMHTTPTransport.drain 按 errorDrainLimitBytes 截断且识别 4xx 思考错误与 SSE 错误块")
    func transportDrainLimitAndErrorClassification() async throws {
        let oversized = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data(repeating: 0x41, count: 10_000))
            continuation.yield(Data(repeating: 0x42, count: 10_000))
            continuation.finish()
        }
        let drained = try await LLMHTTPTransport.drain(oversized)
        #expect(drained.utf8.count == LLMHTTPTransport.errorDrainLimitBytes)

        #expect(LLMHTTPTransport.isUnsupportedReasoning(status: 400, body: "Unsupported parameter: reasoning_effort"))
        #expect(LLMHTTPTransport.isUnsupportedReasoning(status: 422, body: "unknown field enable_thinking"))
        #expect(LLMHTTPTransport.isUnsupportedReasoning(status: 400, body: "reasoning is mandatory"))
        #expect(LLMHTTPTransport.isUnsupportedReasoning(status: 400, body: "推理不可关闭"))
        #expect(!LLMHTTPTransport.isUnsupportedReasoning(status: 500, body: "reasoning is mandatory"))
        #expect(!LLMHTTPTransport.isUnsupportedReasoning(status: 400, body: "invalid model"))

        #expect(AnthropicClient.isUnsupportedThinking(status: 400, body: "output_config is invalid"))
        #expect(AnthropicClient.isUnsupportedThinking(status: 400, body: "thinking.type not supported"))
        #expect(!AnthropicClient.isUnsupportedThinking(status: 401, body: "thinking"))
        #expect(!AnthropicClient.isUnsupportedThinking(status: 400, body: "invalid model"))

        let errorJSON = #"{"error":{"message":"rate limit exceeded","type":"rate_limit"}}"#
        #expect(OpenAICompatibleClient.streamErrorDetail(from: Data(errorJSON.utf8)) == "rate_limit：rate limit exceeded")
        let normalJSON = #"{"choices":[{"delta":{"content":"hi"}}]}"#
        #expect(OpenAICompatibleClient.streamErrorDetail(from: Data(normalJSON.utf8)) == nil)
        #expect(LLMError.streamError(detail: "x").localizedDescription == "生成中断：x")
    }

    @Test("工具请求首次省略思考，400 降级重试时无条件附带 thinking.disabled")
    func toolRequestOmitThinkingAndForceDisabledRetry() throws {
        let sampleTool = LLMToolDefinition(
            name: "grep_manuscript",
            description: "测试工具",
            parametersJSON: #"{"type":"object","properties":{}}"#
        )
        var req = LLMRequest(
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
        let first = try JSONDecoder().decode(
            JSONValue.self,
            from: req.jsonBody(
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-flash", thinkingLevel: .high)
            )
        )
        #expect(first["thinking"] == nil)
        #expect(first["parallel_tool_calls"]?.boolValue == false)
        #expect(first["max_tokens"]?.intValue == 8_192)
        #expect(first["tools"]?.arrayValue?.count == 1)

        req.omitThinking = false
        req.forceThinkingDisabledLiteral = true
        let retry = try JSONDecoder().decode(
            JSONValue.self,
            from: req.jsonBody(
                provider: ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .high)
            )
        )
        #expect(retry["thinking"]?["type"]?.stringValue == "disabled")
    }

    @Test("LLM 取消错误三形状归一化，超时不被误判为取消")
    func cancellationShapeNormalization() {
        #expect(CancellationError().isLLMCancellation)
        #expect(LLMError.cancelled.isLLMCancellation)
        #expect(URLError(.cancelled).isLLMCancellation)
        #expect(!URLError(.timedOut).isLLMCancellation)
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
        let reported = LLMTokenUsage.resolveTotal(
            reportedPrompt: 320,
            reportedCompletion: 180,
            reportedTotal: 500,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "先描写推门动作",
            toolCalls: [],
            emittedAnything: true
        )
        #expect(reported == 500)

        let partial = LLMTokenUsage.resolveTotal(
            reportedPrompt: 320,
            reportedCompletion: 0,
            reportedTotal: nil,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "先描写推门动作",
            toolCalls: [],
            emittedAnything: true
        )
        #expect(partial == 320 + TokenEstimator.estimate("少年推开木门。\n先描写推门动作"))

        let fallback = LLMTokenUsage.resolveTotal(
            reportedPrompt: nil,
            reportedCompletion: nil,
            reportedTotal: nil,
            request: req,
            outputText: "少年推开木门。",
            reasoningText: "",
            toolCalls: [],
            emittedAnything: true
        )
        #expect(fallback > 15)

        let notEmitted = LLMTokenUsage.resolveTotal(
            reportedPrompt: nil,
            reportedCompletion: nil,
            reportedTotal: nil,
            request: req,
            outputText: "",
            reasoningText: "",
            toolCalls: [],
            emittedAnything: false
        )
        #expect(notEmitted == 0)
    }
}
