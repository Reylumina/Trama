import CoreContextKit
@testable import CoreLLMKit
import CoreModelKit
import Foundation
import Testing

@Suite("CoreLLMKit 协议编解码与缓存断点", .tags(.llm))
struct CoreLLMWireCodecTests {

    @Test("responseFormat 在 OpenAI Chat / Responses / Gemini 请求体中的原生编码")
    func responseFormatEncoding() throws {
        let schema = try #require(JSONValue.parse("""
        {"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}
        """))
        let makeRequest = { (format: LLMResponseFormat) in
            LLMRequest(
                model: "test-model",
                messages: [.user("hello")],
                stream: false,
                responseFormat: format
            )
        }

        let oaiProvider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "test-model",
            preset: .openAI
        )
        let chatSchemaBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(
                for: makeRequest(.jsonSchema(name: "answer_schema", schema: schema)),
                provider: oaiProvider
            )
        )
        let chatFormat = try #require(chatSchemaBody["response_format"])
        #expect(chatFormat["type"]?.stringValue == "json_schema")
        #expect(chatFormat["json_schema"]?["name"]?.stringValue == "answer_schema")
        #expect(chatFormat["json_schema"]?["strict"]?.boolValue == true)
        #expect(chatFormat["json_schema"]?["schema"] == schema)

        let chatObjectBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(
                for: makeRequest(.jsonObject),
                provider: oaiProvider
            )
        )
        #expect(chatObjectBody["response_format"]?["type"]?.stringValue == "json_object")
        #expect(chatObjectBody["response_format"]?["json_schema"] == nil)

        let responsesProvider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "test-model",
            preset: .openAI,
            wireProtocol: .responses
        )
        let responsesSchemaBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(
                for: makeRequest(.jsonSchema(name: "answer_schema", schema: schema, strict: false)),
                provider: responsesProvider
            )
        )
        let textFormat = try #require(responsesSchemaBody["text"]?["format"])
        #expect(textFormat["type"]?.stringValue == "json_schema")
        #expect(textFormat["name"]?.stringValue == "answer_schema")
        #expect(textFormat["schema"] == schema)
        #expect(textFormat["strict"]?.boolValue == false)

        let responsesTextBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(
                for: makeRequest(.text),
                provider: responsesProvider
            )
        )
        #expect(responsesTextBody["text"]?["format"]?["type"]?.stringValue == "text")

        let anthropicProvider = ProviderSetting(
            kind: .anthropic,
            baseURL: "https://api.anthropic.com",
            model: "claude-opus-5-6"
        )
        let anthropicSchemaBody = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(
                for: makeRequest(.jsonSchema(name: "answer_schema", schema: schema)),
                provider: anthropicProvider
            )
        )
        #expect(anthropicSchemaBody["output_config"]?["format"]?["type"]?.stringValue == "json_schema")
        #expect(anthropicSchemaBody["output_config"]?["format"]?["schema"] == schema)

        let anthropicObjectBody = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(
                for: makeRequest(.jsonObject),
                provider: anthropicProvider
            )
        )
        #expect(anthropicObjectBody["output_config"] == nil)

        let geminiProvider = ProviderSetting(
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "test-model"
        )
        let geminiSchemaBody = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(
                for: makeRequest(.jsonSchema(name: "answer_schema", schema: schema)),
                provider: geminiProvider
            )
        )
        #expect(geminiSchemaBody["generationConfig"]?["responseMimeType"]?.stringValue == "application/json")
        #expect(geminiSchemaBody["generationConfig"]?["responseSchema"] == schema)

        let geminiObjectBody = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(
                for: makeRequest(.jsonObject),
                provider: geminiProvider
            )
        )
        #expect(geminiObjectBody["generationConfig"]?["responseMimeType"]?.stringValue == "application/json")
        #expect(geminiObjectBody["generationConfig"]?["responseSchema"] == nil)

        let plainBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false),
                provider: oaiProvider
            )
        )
        #expect(plainBody["response_format"] == nil)
    }

    @Test("OpenAI / Responses / Anthropic / Gemini 请求编码与响应解码")
    func multiProtocolWireCodecs() throws {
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
        let oaiBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(for: oaiReq, provider: oaiProvider)
        )
        #expect(oaiBody["model"]?.stringValue == "gpt-6-luna")
        let oaiCodec = OpenAICompatibleClient(baseURL: oaiProvider.wireBaseURL, apiKey: "k", provider: oaiProvider)
        let oaiDecoded = try oaiCodec.decodeCompletion(from: Data("""
        {"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}
        """.utf8))
        #expect(oaiDecoded.text == "ok")
        #expect(oaiDecoded.promptTokens == 10)

        let respProvider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-luna",
            preset: .openAI,
            wireProtocol: .responses
        )
        let respBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(for: oaiReq, provider: respProvider)
        )
        #expect(respBody["store"]?.boolValue == false)
        let respCodec = OpenAIResponsesClient(baseURL: respProvider.wireBaseURL, apiKey: "k", provider: respProvider)
        let respDecoded = try respCodec.decodeCompletion(from: Data("""
        {"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"resp-ok"}]}],"usage":{"input_tokens":8,"output_tokens":4,"total_tokens":12}}
        """.utf8))
        #expect(respDecoded.text == "resp-ok")
        #expect(respDecoded.totalTokens == 12)

        let anthProvider = ProviderSetting(
            kind: .anthropic,
            baseURL: "https://api.anthropic.com",
            model: "claude-opus-5-6"
        )
        let anthReq = LLMRequest(
            model: "claude-opus-5-6",
            messages: [.system("sys"), .user("hello")],
            stream: false,
            maxTokens: 128
        )
        let anthBody = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(for: anthReq, provider: anthProvider)
        )
        #expect(anthBody["model"]?.stringValue == "claude-opus-5-6")
        let anthCodec = AnthropicClient(baseURL: anthProvider.wireBaseURL, apiKey: "k", provider: anthProvider)
        let anthDecoded = try anthCodec.decodeCompletion(from: Data("""
        {"content":[{"type":"text","text":"claude-ok"}],"stop_reason":"max_tokens","usage":{"input_tokens":6,"output_tokens":3}}
        """.utf8))
        #expect(anthDecoded.text == "claude-ok")
        #expect(anthDecoded.finishReason == "length")

        let gemProvider = ProviderSetting(
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "gemini-4-neon"
        )
        let gemBody = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(for: oaiReq, provider: gemProvider)
        )
        #expect(gemBody["systemInstruction"] != nil)
        let gemCodec = GeminiClient(baseURL: gemProvider.wireBaseURL, apiKey: "k", provider: gemProvider)
        let gemDecoded = try gemCodec.decodeCompletion(from: Data("""
        {"candidates":[{"content":{"parts":[{"text":"gem-ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":2,"totalTokenCount":9}}
        """.utf8))
        #expect(gemDecoded.text == "gem-ok")
        #expect(gemDecoded.totalTokens == 9)
    }

    @Test("Gemini 域名规范化、默认模型与思考温度策略")
    func geminiProtocolAndNormalization() throws {
        #expect(GeminiClient.normalizedBaseURL("https://generativelanguage.googleapis.com/v1beta/") == "https://generativelanguage.googleapis.com")
        #expect(ProviderKind.gemini.defaultBaseURL == "https://generativelanguage.googleapis.com")
        #expect(ModelCatalog.latest(for: .gemini) == "gemini-4-neon")
        #expect(ModelCatalog.latest(for: .openRouter) == "deepseek/deepseek-v4.1-flash-1214")

        let provider = ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .high)
        let withThinking = try JSONDecoder().decode(
            JSONValue.self,
            from: GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-neon",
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
                    model: "gemini-4-neon",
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
            model: "gpt-6.3-astra",
            wireProtocol: .responses
        )
        let responsesBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAIResponsesClient.requestBody(
                for: LLMRequest(
                    model: "gpt-6.3-astra",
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
                for: LLMRequest(model: "gpt-6.3-astra", messages: [.system("STATIC_ONLY"), .user("hello")], stream: false),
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
                    model: "claude-opus-5-6",
                    messages: [.system(longSystem), .user("后续")],
                    stream: false,
                    extendedCacheTTL: true
                ),
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-6")
            )
        )
        let cacheControl = anthropicBody["system"]?.arrayValue?.first?["cache_control"]
        #expect(cacheControl?["type"]?.stringValue == "ephemeral")
        #expect(cacheControl?["ttl"]?.stringValue == "1h")
    }

    @Test("Anthropic 消息合并、adaptive 思考与强制工具调用互斥约束")
    func anthropicMessageMergingAndToolConstraints() throws {
        let leadingAssistant = LLMRequest(
            model: "claude-opus-5-6",
            messages: [.system("sys"), .assistant("prev"), .user("u1"), .user("u2")],
            stream: false,
            temperature: 0.7,
            maxTokens: 4096
        )
        let anthropicHigh = ProviderSetting(kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .high)
        let obj = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(for: leadingAssistant, provider: anthropicHigh)
        )
        #expect(obj["system"]?.stringValue == "sys")
        let msgs = obj["messages"]?.arrayValue ?? []
        #expect(msgs.first?["role"]?.stringValue == "user")
        #expect(msgs.count == 3)
        #expect(obj["thinking"]?["type"]?.stringValue == "adaptive")
        #expect(obj["output_config"]?["effort"]?.stringValue == "high")
        #expect(obj["temperature"] == nil)

        let toolReq = LLMRequest(
            model: "claude-opus-5-6",
            messages: [.user("extract")],
            stream: false,
            maxTokens: 4096,
            tools: [LLMToolDefinition(name: "create_character_card", description: "d", parametersJSON: #"{"type":"object"}"#)],
            toolChoiceName: "create_character_card",
            parallelToolCalls: false
        )
        let toolObj = try JSONDecoder().decode(
            JSONValue.self,
            from: AnthropicClient.requestBody(
                for: toolReq,
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .max)
            )
        )
        #expect(toolObj["thinking"] == nil)
        #expect(toolObj["tool_choice"]?["name"]?.stringValue == "create_character_card")
        #expect(ModelCatalog.latest(for: .anthropic) == "claude-opus-5-6")
    }

    @Test("Anthropic 在 tool_use 之前保留带 signature 的 thinking 块")
    func anthropicThinkingSignatureRoundTrip() throws {
        let provider = ProviderSetting(
            kind: .anthropic,
            model: "claude-opus-5-6",
            thinkingLevel: .high
        )
        let call = LLMToolCall(id: "toolu_1", functionName: "read_entity_page", arguments: "{\"entity_id\":\"e1\"}")
        let request = LLMRequest(
            model: "claude-opus-5-6",
            messages: [
                .user("请查阅档案"),
                .assistantToolCalls(
                    [call],
                    content: "",
                    reasoningContent: "先查档案",
                    reasoningSignature: "sig_abc123"
                ),
                .toolResult(callID: "toolu_1", content: "档案内容"),
            ],
            stream: false,
            maxTokens: 1024
        )
        let body = AnthropicClient.requestBody(for: request, provider: provider)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(root["messages"] as? [[String: Any]])
        let assistantBlocks = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(assistantBlocks.first?["type"] as? String == "thinking")
        #expect(assistantBlocks.first?["signature"] as? String == "sig_abc123")
        #expect(assistantBlocks.last?["type"] as? String == "tool_use")
    }

    @Test("Anthropic isUnsupportedThinking 忽略 output_config.format 错误")
    func anthropicUnsupportedThinkingDiscrimination() {
        #expect(!AnthropicClient.isUnsupportedThinking(status: 400, body: "Invalid output_config.format schema"))
        #expect(AnthropicClient.isUnsupportedThinking(status: 400, body: "thinking parameter is not supported"))
        #expect(AnthropicClient.isUnsupportedThinking(status: 422, body: "output_config.effort unsupported"))
    }

    @Test("OpenAIResponsesClient 在无工具时省略 tool_choice 与 parallel_tool_calls")
    func responsesClientEmptyTools() throws {
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-sol",
            preset: .openAI,
            wireProtocol: .responses
        )
        let request = LLMRequest(
            model: "gpt-6-sol",
            messages: [.user("你好")],
            stream: false,
            maxTokens: 128,
            tools: nil,
            toolChoiceName: "search",
            parallelToolCalls: false
        )
        let body = OpenAIResponsesClient.requestBody(for: request, provider: provider)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(root["tool_choice"] == nil)
        #expect(root["parallel_tool_calls"] == nil)
    }

    @Test("OpenAIResponsesClient 流式收尾将空工具参数规范为 {}")
    func responsesClientEmptyArgsFinalized() throws {
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-sol",
            preset: .openAI,
            wireProtocol: .responses
        )
        let client = OpenAIResponsesClient(
            baseURL: "https://api.openai.com/v1",
            apiKey: "test",
            provider: provider
        )
        var state = client.makeStreamState()
        var collector = LLMStreamCollector(useThinkTagSplitter: false)
        let event = """
        {"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"ping","arguments":""}}
        """
        let stream = AsyncThrowingStream<LLMStreamEvent, Error> { continuation in
            let handled = try? client.consumeStreamPayload(
                Data(event.utf8),
                event: nil,
                state: &state,
                collector: &collector,
                continuation: continuation
            )
            #expect(handled == true)
            continuation.finish()
        }
        _ = stream
        let calls = client.finalizedToolCalls(state: state)
        #expect(calls.count == 1)
        #expect(calls[0].id == "call_1")
        #expect(calls[0].arguments == "{}")
    }
}
