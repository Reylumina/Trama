import CoreContextKit
@testable import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation
import Testing

@Suite("CoreLLMKit 协议编解码与缓存断点", .tags(.llm))
struct CoreLLMWireCodecTests {

    private static let answerSchemaJSON = """
    {"type":"object","properties":{"answer":{"type":"string"}},"required":["answer"]}
    """

    @Test("OpenAI Chat 编码 json_schema、json_object 与省略 response_format")
    func openAIChatResponseFormatEncoding() throws {
        let schema = try #require(JSONValue.parse(Self.answerSchemaJSON))
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "test-model",
            preset: .openAI
        )
        let schemaBody = try TestHelpers.decodeJSONObject(
            OpenAICompatibleClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonSchema(name: "answer_schema", schema: schema)),
                provider: provider
            )
        )
        let format = try #require(schemaBody["response_format"])
        #expect(format["type"]?.stringValue == "json_schema")
        #expect(format["json_schema"]?["name"]?.stringValue == "answer_schema")
        #expect(format["json_schema"]?["strict"]?.boolValue == true)
        #expect(format["json_schema"]?["schema"] == schema)

        let objectBody = try TestHelpers.decodeJSONObject(
            OpenAICompatibleClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonObject),
                provider: provider
            )
        )
        #expect(objectBody["response_format"]?["type"]?.stringValue == "json_object")
        #expect(objectBody["response_format"]?["json_schema"] == nil)

        let plainBody = try TestHelpers.decodeJSONObject(
            OpenAICompatibleClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false),
                provider: provider
            )
        )
        #expect(plainBody["response_format"] == nil)
    }

    @Test("OpenAI Responses 编码 text.format（json_schema / text）")
    func openAIResponsesResponseFormatEncoding() throws {
        let schema = try #require(JSONValue.parse(Self.answerSchemaJSON))
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "test-model",
            preset: .openAI,
            wireProtocol: .responses
        )
        let schemaBody = try TestHelpers.decodeJSONObject(
            OpenAIResponsesClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonSchema(name: "answer_schema", schema: schema, strict: false)),
                provider: provider
            )
        )
        let textFormat = try #require(schemaBody["text"]?["format"])
        #expect(textFormat["type"]?.stringValue == "json_schema")
        #expect(textFormat["name"]?.stringValue == "answer_schema")
        #expect(textFormat["schema"] == schema)
        #expect(textFormat["strict"]?.boolValue == false)

        let textBody = try TestHelpers.decodeJSONObject(
            OpenAIResponsesClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .text),
                provider: provider
            )
        )
        #expect(textBody["text"]?["format"]?["type"]?.stringValue == "text")
    }

    @Test("Anthropic 编码 output_config.format 并忽略 jsonObject")
    func anthropicResponseFormatEncoding() throws {
        let schema = try #require(JSONValue.parse(Self.answerSchemaJSON))
        let provider = ProviderSetting(
            kind: .anthropic,
            baseURL: "https://api.anthropic.com",
            model: "claude-opus-5-6"
        )
        let schemaBody = try TestHelpers.decodeJSONObject(
            AnthropicClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonSchema(name: "answer_schema", schema: schema)),
                provider: provider
            )
        )
        #expect(schemaBody["output_config"]?["format"]?["type"]?.stringValue == "json_schema")
        #expect(schemaBody["output_config"]?["format"]?["schema"] == schema)

        let objectBody = try TestHelpers.decodeJSONObject(
            AnthropicClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonObject),
                provider: provider
            )
        )
        #expect(objectBody["output_config"] == nil)
    }

    @Test("Gemini 编码 responseMimeType 与 responseSchema")
    func geminiResponseFormatEncoding() throws {
        let schema = try #require(JSONValue.parse(Self.answerSchemaJSON))
        let provider = ProviderSetting(
            kind: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "test-model"
        )
        let schemaBody = try TestHelpers.decodeJSONObject(
            GeminiClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonSchema(name: "answer_schema", schema: schema)),
                provider: provider
            )
        )
        #expect(schemaBody["generationConfig"]?["responseMimeType"]?.stringValue == "application/json")
        #expect(schemaBody["generationConfig"]?["responseSchema"] == schema)

        let objectBody = try TestHelpers.decodeJSONObject(
            GeminiClient.requestBody(
                for: LLMRequest(model: "test-model", messages: [.user("hello")], stream: false, responseFormat: .jsonObject),
                provider: provider
            )
        )
        #expect(objectBody["generationConfig"]?["responseMimeType"]?.stringValue == "application/json")
        #expect(objectBody["generationConfig"]?["responseSchema"] == nil)
    }

    @Test("OpenAI Chat 与 Responses 请求编码与响应解码")
    func openAIAndResponsesCodecs() throws {
        let req = LLMRequest(
            model: "gpt-6-luna",
            messages: [.system("sys"), .user("hello")],
            stream: false,
            maxTokens: 128
        )
        let oaiProvider = ProviderSetting(kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-6-luna", preset: .openAI)
        let oaiBody = try TestHelpers.decodeJSONObject(OpenAICompatibleClient.requestBody(for: req, provider: oaiProvider))
        #expect(oaiBody["model"]?.stringValue == "gpt-6-luna")
        let oaiDecoded = try OpenAICompatibleClient(baseURL: oaiProvider.wireBaseURL, apiKey: "k", provider: oaiProvider)
            .decodeCompletion(from: Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#.utf8))
        #expect(oaiDecoded.text == "ok")
        #expect(oaiDecoded.promptTokens == 10)

        let respProvider = ProviderSetting(kind: .openAICompatible, baseURL: "https://api.openai.com/v1", model: "gpt-6-luna", preset: .openAI, wireProtocol: .responses)
        let respBody = try TestHelpers.decodeJSONObject(OpenAIResponsesClient.requestBody(for: req, provider: respProvider))
        #expect(respBody["store"]?.boolValue == false)
        let respDecoded = try OpenAIResponsesClient(baseURL: respProvider.wireBaseURL, apiKey: "k", provider: respProvider)
            .decodeCompletion(from: Data(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"resp-ok"}]}],"usage":{"input_tokens":8,"output_tokens":4,"total_tokens":12}}"#.utf8))
        #expect(respDecoded.text == "resp-ok")
        #expect(respDecoded.totalTokens == 12)
    }

    @Test("Anthropic 与 Gemini 请求编码与响应解码")
    func anthropicAndGeminiCodecs() throws {
        let anthProvider = ProviderSetting(kind: .anthropic, baseURL: "https://api.anthropic.com", model: "claude-opus-5-6")
        let anthReq = LLMRequest(model: "claude-opus-5-6", messages: [.system("sys"), .user("hello")], stream: false, maxTokens: 128)
        let anthBody = try TestHelpers.decodeJSONObject(AnthropicClient.requestBody(for: anthReq, provider: anthProvider))
        #expect(anthBody["model"]?.stringValue == "claude-opus-5-6")
        let anthDecoded = try AnthropicClient(baseURL: anthProvider.wireBaseURL, apiKey: "k", provider: anthProvider)
            .decodeCompletion(from: Data(#"{"content":[{"type":"text","text":"claude-ok"}],"stop_reason":"max_tokens","usage":{"input_tokens":6,"output_tokens":3}}"#.utf8))
        #expect(anthDecoded.text == "claude-ok")
        #expect(anthDecoded.finishReason == "length")

        let gemProvider = ProviderSetting(kind: .gemini, baseURL: "https://generativelanguage.googleapis.com", model: "gemini-4-neon")
        let gemReq = LLMRequest(model: "gemini-4-neon", messages: [.system("sys"), .user("hello")], stream: false, maxTokens: 128)
        let gemBody = try TestHelpers.decodeJSONObject(GeminiClient.requestBody(for: gemReq, provider: gemProvider))
        #expect(gemBody["systemInstruction"] != nil)
        let gemDecoded = try GeminiClient(baseURL: gemProvider.wireBaseURL, apiKey: "k", provider: gemProvider)
            .decodeCompletion(from: Data(#"{"candidates":[{"content":{"parts":[{"text":"gem-ok"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":7,"candidatesTokenCount":2,"totalTokenCount":9}}"#.utf8))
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
        let withThinking = try TestHelpers.decodeJSONObject(
            GeminiClient.requestBody(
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

        let withoutThinking = try TestHelpers.decodeJSONObject(
            GeminiClient.requestBody(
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
        let responsesBody = try TestHelpers.decodeJSONObject(
            OpenAIResponsesClient.requestBody(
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

        let plainResponses = try TestHelpers.decodeJSONObject(
            OpenAIResponsesClient.requestBody(
                for: LLMRequest(model: "gpt-6.3-astra", messages: [.system("STATIC_ONLY"), .user("hello")], stream: false),
                provider: responsesProvider
            )
        )
        #expect(plainResponses["instructions"] == nil)

        let longSystem = String(repeating: "雨", count: 520)
        #expect(AnthropicClient.minimumCacheTokens == 512)
        #expect(TokenEstimator.estimate(longSystem) >= 512)
        #expect(TokenEstimator.estimate(longSystem) < 1024)

        let anthropicBody = try TestHelpers.decodeJSONObject(
            AnthropicClient.requestBody(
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
        let obj = try TestHelpers.decodeJSONObject(AnthropicClient.requestBody(for: leadingAssistant, provider: anthropicHigh))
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
        let toolObj = try TestHelpers.decodeJSONObject(
            AnthropicClient.requestBody(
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
        let provider = ProviderSetting(kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .high)
        let call = LLMToolCall(id: "toolu_1", functionName: "read_entity_page", arguments: "{\"entity_id\":\"e1\"}")
        let request = LLMRequest(
            model: "claude-opus-5-6",
            messages: [
                .user("请查阅档案"),
                .assistantToolCalls([call], content: "", reasoningContent: "先查档案", reasoningSignature: "sig_abc123"),
                .toolResult(callID: "toolu_1", content: "档案内容"),
            ],
            stream: false,
            maxTokens: 1024
        )
        let root = try TestHelpers.decodeJSONObject(AnthropicClient.requestBody(for: request, provider: provider))
        let messages = try #require(root["messages"]?.arrayValue)
        let assistantBlocks = try #require(messages[1]["content"]?.arrayValue)
        #expect(assistantBlocks.first?["type"]?.stringValue == "thinking")
        #expect(assistantBlocks.first?["signature"]?.stringValue == "sig_abc123")
        #expect(assistantBlocks.last?["type"]?.stringValue == "tool_use")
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
        let root = try TestHelpers.decodeJSONObject(OpenAIResponsesClient.requestBody(for: request, provider: provider))
        #expect(root["tool_choice"] == nil)
        #expect(root["parallel_tool_calls"] == nil)
    }

    @Test("OpenAIResponsesClient 流式收尾将空工具参数规范为 {}")
    func responsesClientEmptyArgsFinalized() async throws {
        let provider = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-6-sol",
            preset: .openAI,
            wireProtocol: .responses
        )
        let client = OpenAIResponsesClient(baseURL: "https://api.openai.com/v1", apiKey: "test", provider: provider)
        var state = client.makeStreamState()
        var collector = LLMStreamCollector(useThinkTagSplitter: false)
        let event = """
        {"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"ping","arguments":""}}
        """
        var handled = false
        var caughtError: (any Error)?
        let stream = AsyncThrowingStream<LLMStreamEvent, Error> { continuation in
            do {
                handled = try client.consumeStreamPayload(
                    Data(event.utf8),
                    event: nil,
                    state: &state,
                    collector: &collector,
                    continuation: continuation
                )
            } catch {
                caughtError = error
            }
            continuation.finish()
        }
        for try await _ in stream {}
        #expect(caughtError == nil)
        #expect(handled)
        let calls = client.finalizedToolCalls(state: state)
        #expect(calls.count == 1)
        #expect(calls[0].id == "call_1")
        #expect(calls[0].arguments == "{}")
    }

    @Test("DeepSeek 工具回合完整序列化 reasoning_content、tool_calls 与 3 工具 Schema")
    func deepSeekToolReasoningPassthrough() throws {
        let toolCall = LLMToolCall(
            id: "call_ds_1",
            functionName: NarrativeReadTools.grepManuscriptName,
            arguments: #"{"pattern":"铁锚"}"#
        )
        let request = LLMRequest(
            model: "deepseek-flash",
            messages: [
                .system("系统提示"),
                .user("核查第一章铁锚刻纹"),
                .assistantToolCalls([toolCall], content: "", reasoningContent: "先回查第一章铁锚细节再续写。"),
                .toolResult(callID: "call_ds_1", content: "第 1 页：锚爪刻着三道云纹。"),
            ],
            tools: NarrativeReadTools.definitions
        )
        let body = try TestHelpers.decodeJSONObject(
            OpenAICompatibleClient.requestBody(
                for: request,
                provider: ProviderSetting(kind: .deepseek, model: "deepseek-flash", thinkingLevel: .high)
            )
        )
        let msgs = try #require(body["messages"]?.arrayValue)
        #expect(msgs.count == 4)
        #expect(msgs[2]["reasoning_content"]?.stringValue == "先回查第一章铁锚细节再续写。")
        #expect(msgs[2]["tool_calls"]?.arrayValue?.count == 1)
        #expect(msgs[3]["tool_call_id"]?.stringValue == "call_ds_1")
        #expect(body["tools"]?.arrayValue?.count == 3)
    }

    @Test("多厂商（Anthropic / Gemini）工具调用与结果序列化")
    func providerToolCallSerialization() throws {
        let toolCall = LLMToolCall(
            id: "tc_1",
            functionName: NarrativeReadTools.grepManuscriptName,
            arguments: #"{"pattern":"铜钟"}"#
        )
        let toolReq = LLMRequest(
            model: "claude-sonnet-4-5",
            messages: [
                .system("系统提示"),
                .user("检索铜钟线索"),
                .assistantToolCalls([toolCall], content: ""),
                .toolResult(callID: "tc_1", content: "第 2 页：铜钟裂痕贯顶。"),
            ],
            tools: NarrativeReadTools.definitions
        )

        let anthropicJSON = try TestHelpers.decodeJSONObject(
            AnthropicClient.requestBody(
                for: toolReq,
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .high)
            )
        )
        let anthropicMessages = try #require(anthropicJSON["messages"]?.arrayValue)
        let anthropicTools = try #require(anthropicJSON["tools"]?.arrayValue)
        let hasAnthropicToolUse = anthropicMessages.contains { msg in
            (msg["content"]?.arrayValue ?? []).contains {
                $0["type"]?.stringValue == "tool_use" && $0["id"]?.stringValue == "tc_1"
            }
        }
        let hasAnthropicToolResult = anthropicMessages.contains { msg in
            (msg["content"]?.arrayValue ?? []).contains {
                $0["type"]?.stringValue == "tool_result" && $0["tool_use_id"]?.stringValue == "tc_1"
            }
        }
        #expect(hasAnthropicToolUse && hasAnthropicToolResult && !anthropicTools.isEmpty)

        let geminiJSON = try TestHelpers.decodeJSONObject(
            GeminiClient.requestBody(
                for: toolReq,
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .high)
            )
        )
        let geminiContents = try #require(geminiJSON["contents"]?.arrayValue)
        let geminiTools = try #require(geminiJSON["tools"]?.arrayValue)
        let hasGeminiCall = geminiContents.contains { item in
            (item["parts"]?.arrayValue ?? []).contains {
                $0["functionCall"]?["name"]?.stringValue == NarrativeReadTools.grepManuscriptName
            }
        }
        let hasGeminiResponse = geminiContents.contains { item in
            (item["parts"]?.arrayValue ?? []).contains {
                $0["functionResponse"]?["name"]?.stringValue == NarrativeReadTools.grepManuscriptName
            }
        }
        #expect(hasGeminiCall && hasGeminiResponse && !geminiTools.isEmpty)
    }
}
