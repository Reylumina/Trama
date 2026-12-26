import CoreLLMKit
import CoreModelKit
import Foundation
import Testing

@Suite("CoreLLMKit 服务商能力矩阵与元数据缓存", .tags(.llm))
struct CoreLLMProviderMetadataTests {

    private static func makeIsolatedCache() throws -> (ModelThinkingCache, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-thinking-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("trama_model_thinking_specs.json")
        return (ModelThinkingCache(fileURL: url), dir)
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

    @Test(
        "预设域名反推严格匹配 host 与 OpenCode /go 路径",
        arguments: [
            ("https://api.kimi.com/coding/v1", OpenAICompatiblePreset.custom),
            ("https://api.moonshot.cn/v1", .kimi),
            ("https://open.bigmodel.cn/api/paas/v4", .zai),
            ("https://opencode.ai/zen/go/v1", .openCodeGo),
            ("https://opencode.ai/zen/v1", .custom),
        ]
    )
    func presetHostMatching(baseURL: String, expected: OpenAICompatiblePreset) {
        #expect(OpenAICompatiblePreset.match(baseURL: baseURL) == expected)
    }

    @Test("ProviderSetting 线路配置、协议切换与品牌识别")
    func providerWireConfigAndBranding() {
        let go = ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)
        #expect(go.baseURL == "https://opencode.ai/inference/go/openai/v1")
        #expect(go.requestStyle.sessionHeader == "x-opencode-session")
        #expect(!go.requestStyle.sendsStreamOptions)
        #expect(go.resolvedModel == "deepseek-v4.1-flash")
        #expect(go.modelsBaseURL == "https://opencode.ai/inference/go/openai/v1")

        var messagesGo = go
        messagesGo.applyWireProtocol(.anthropicMessages)
        #expect(messagesGo.baseURL == "https://opencode.ai/inference/go/anthropic/v1")
        #expect(messagesGo.wireBaseURL == "https://opencode.ai/inference/go/anthropic/v1")

        var kimiMessages = ProviderSetting(kind: .openAICompatible, preset: .kimi)
        kimiMessages.applyWireProtocol(.anthropicMessages)
        #expect(kimiMessages.modelsBaseURL == "https://api.moonshot.cn/v1")

        let proxy = ProviderSetting(
            kind: .openAICompatible,
            baseURL: "https://proxy.example.com/v1",
            model: "m",
            preset: .openCodeGo
        )
        #expect(proxy.wireBaseURL == "https://proxy.example.com/v1")
        #expect(proxy.requestStyle.sessionHeader != nil)
        #expect(ProviderSetting(kind: .openAICompatible, preset: .miniMax).requestStyle.messagesAuth == .bearer)
        #expect(ProviderSetting(kind: .openAICompatible, preset: .openDesign).requestStyle.messagesAuth == .bearer)
        #expect(go.requestStyle.messagesAuth == .xApiKey)
        #expect(ProviderSetting(kind: .anthropic).requestStyle.messagesAuth == .xApiKey)

        #expect(ProviderBrand.matchingBrand(baseURL: "https://api.kimi.com/coding/v1") == .kimi)
        #expect(ProviderBrand.matchingBrand(baseURL: "https://open.bigmodel.cn/api/coding/paas/v4") == .zai)
        #expect(ProviderBrand.matchingBrand(baseURL: "https://api.deepseek.com") == nil)
        #expect(ProviderBrand.matchingBrand(baseURL: "https://proxy.example.com/openai/v1") == nil)
    }

    @Test(
        "ThinkingLevel 7 级阶梯解析",
        arguments: [
            (" off ", ThinkingLevel.off),
            ("none", .off),
            ("DISABLED", .off),
            ("no_think", .off),
            ("minimal", .minimal),
            ("LOW", .low),
            ("medium", .medium),
            ("high", .high),
            ("xhigh", .xhigh),
            ("max", .max),
            ("unknown", nil),
        ]
    )
    func thinkingLevelParsing(raw: String, expected: ThinkingLevel?) {
        #expect(ThinkingLevel.parse(raw) == expected)
    }

    @Test("ThinkingLevel 顺序、rank 与 Gemini MINIMAL 映射")
    func thinkingLevelLadderAndGeminiWire() {
        #expect(ThinkingLevel.allCases == [.off, .minimal, .low, .medium, .high, .xhigh, .max])
        #expect(ThinkingLevel.fullOnLadder == [.minimal, .low, .medium, .high, .xhigh, .max])
        #expect(ThinkingLevel.off.rank == 0)
        #expect(ThinkingLevel.minimal.rank == 1)
        #expect(ThinkingLevel.low.rank == 2)
        #expect(ThinkingLevel.max.rank == 6)

        let minimal = ResolvedThinking(
            level: .minimal,
            wireFormat: .geminiThinkingConfig,
            constraints: ThinkingConstraints(),
            omitThinking: false,
            forceThinkingDisabledLiteral: false
        )
        #expect(minimal.geminiWireLevel == "MINIMAL")
    }

    @Test("各服务商思考档位编码矩阵、显式关闭覆盖与不可关闭归一化")
    func thinkingCapabilityMatrixAcrossProviders() throws {
        let base = LLMRequest(model: "m", messages: [.user("hi")], stream: false)
        func body(_ request: LLMRequest, provider: ProviderSetting) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: request.jsonBody(provider: provider))
        }

        let dsOff = try body(base, provider: ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .off))
        #expect(dsOff["thinking"]?["type"]?.stringValue == "disabled")
        #expect(dsOff["reasoning_effort"] == nil)

        let dsMaxProvider = ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .max)
        let dsMax = try body(base, provider: dsMaxProvider)
        #expect(dsMax["thinking"]?["type"]?.stringValue == "enabled")
        #expect(dsMax["reasoning_effort"]?.stringValue == "max")

        let forcedOff = LLMRequest(
            model: "m",
            messages: [.user("hi")],
            stream: false,
            thinkingIntent: .disabled,
            failOnLength: true
        )
        let structured = try body(forcedOff, provider: dsMaxProvider)
        #expect(structured["thinking"]?["type"]?.stringValue == "disabled")
        #expect(structured["reasoning_effort"] == nil)

        let router = try body(base, provider: ProviderSetting(kind: .openRouter, model: "m", thinkingLevel: .low))
        #expect(router["reasoning"]?["effort"]?.stringValue == "low")
        #expect(router["reasoning_effort"] == nil)

        let compat = try body(base, provider: ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .high))
        #expect(compat["reasoning_effort"]?.stringValue == "high")

        let quiet = try body(base, provider: ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .off))
        #expect(quiet["reasoning"] == nil)
        #expect(quiet["enable_thinking"] == nil)
        #expect(quiet["reasoning_effort"] == nil)

        let qwenOff = try body(base, provider: ProviderSetting(kind: .openAICompatible, model: "qwen4-max", thinkingLevel: .off, preset: .qwen))
        #expect(qwenOff["enable_thinking"]?.boolValue == false)
        let qwenXHigh = try body(base, provider: ProviderSetting(kind: .openAICompatible, model: "qwen4-max", thinkingLevel: .xhigh, preset: .qwen))
        #expect(qwenXHigh["enable_thinking"]?.boolValue == true)
        #expect(qwenXHigh["reasoning_effort"]?.stringValue == "xhigh")

        let zaiProvider = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .zai)
        #expect(zaiProvider.effectiveThinkingLevel == .low)
        #expect(!zaiProvider.thinkingCapability.selectableLevels.contains(.off))

        let miniMaxOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .miniMax)
        #expect(miniMaxOff.effectiveThinkingLevel == .low)
        #expect(try body(base, provider: miniMaxOff)["reasoning_effort"]?.stringValue == "low")

        let hunyuanOff = try body(base, provider: ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .hunyuan))
        #expect(hunyuanOff["reasoning_effort"]?.stringValue == "no_think")
        let hunyuanMed = try body(base, provider: ProviderSetting(kind: .openAICompatible, thinkingLevel: .medium, preset: .hunyuan))
        #expect(hunyuanMed["reasoning_effort"]?.stringValue == "medium")

        let kimiAnthropic = ProviderSetting(
            kind: .openAICompatible,
            thinkingLevel: .high,
            preset: .kimi,
            wireProtocol: .anthropicMessages
        )
        #expect(!kimiAnthropic.thinkingCapability.isSupported)
    }

    @Test("上游 /models 思考元数据（OpenRouter / Anthropic / 动态端点）覆盖本地回退")
    func upstreamMetadataOverridesFallback() throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dynamicJSON = """
        {
          "data": [
            { "id": "dyn-reasoning", "thinking_levels": ["low", "high"] },
            { "id": "dyn-plain", "supported_parameters": ["temperature", "max_tokens"] }
          ]
        }
        """.data(using: .utf8)!
        let parsedIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: dynamicJSON,
            providerID: "dyn-p",
            cache: cache
        )
        #expect(parsedIDs == ["dyn-plain", "dyn-reasoning"])
        let dynReasoning = ProviderSetting(id: "dyn-p", kind: .openAICompatible, model: "dyn-reasoning", thinkingLevel: .medium)
        #expect(dynReasoning.thinkingCapability(for: "dyn-reasoning", cache: cache).selectableLevels == [.off, .low, .high])
        let dynPlain = ProviderSetting(id: "dyn-p", kind: .openAICompatible, model: "dyn-plain", thinkingLevel: .high)
        #expect(!dynPlain.thinkingCapability(for: "dyn-plain", cache: cache).isSupported)

        let routerJSON = #"{"data":[{"id":"or-mandatory","reasoning":{"mandatory":true,"supported_efforts":["max","high","low"]}},{"id":"or-minimal","reasoning":{"supported_efforts":["minimal","high"]}},{"id":"or-bare-mandatory","mandatory":true}]}"#.data(using: .utf8)!
        let routerIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: routerJSON,
            providerID: "or-p",
            cache: cache
        )
        #expect(routerIDs == ["or-bare-mandatory", "or-mandatory", "or-minimal"])
        #expect(cache.hasCachedSpecs(providerID: "or-p"))
        #expect(!cache.hasCachedSpecs(providerID: "missing-p"))

        let mandatory = cache.spec(providerID: "or-p", model: "or-mandatory")
        #expect(mandatory == RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high, .max], canDisable: false))
        let minimal = cache.spec(providerID: "or-p", model: "or-minimal")
        #expect(minimal == RemoteThinkingSpec(supportsReasoning: true, levels: [.minimal, .high], canDisable: nil))
        let bare = ProviderSetting(id: "or-p", kind: .openRouter, model: "or-bare-mandatory", thinkingLevel: .off)
        #expect(bare.thinkingCapability(for: "or-bare-mandatory", cache: cache).selectableLevels == ThinkingLevel.fullOnLadder)

        let anthropicJSON = #"{"data":[{"id":"claude-opus-5-6","capabilities":{"thinking":{"supported":true,"types":{"disabled":{"supported":false}}},"effort":{"low":{"supported":true},"high":{"supported":true},"xhigh":{"supported":false}}}}]}"#.data(using: .utf8)!
        _ = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: anthropicJSON,
            providerID: "anth-p",
            cache: cache
        )
        let claude = ProviderSetting(id: "anth-p", kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .off)
        #expect(claude.thinkingCapability(for: "claude-opus-5-6", cache: cache).selectableLevels == [.low, .high])
    }

    @Test("活跃旗舰模型思考档位回退（Gemini 4 / GPT-6 / DeepSeek / OpenRouter）")
    func activeModelThinkingFallback() throws {
        let carbon = ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .off)
        #expect(carbon.thinkingCapability.selectableLevels == [.low, .medium, .high])
        #expect(carbon.thinkingCapability.normalize(.off) == .low)
        #expect(carbon.thinkingCapability.normalize(.xhigh) == .high)

        let neon = ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .off)
        let helium = ProviderSetting(kind: .gemini, model: "gemini-helium", thinkingLevel: .off)
        #expect(neon.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(helium.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh])

        let forcedTool = LLMRequest(
            model: "gemini-4-carbon",
            messages: [.user("hi")],
            stream: false,
            tools: [LLMToolDefinition(name: "read", description: "d", parametersJSON: #"{"type":"object"}"#)],
            toolChoiceName: "read"
        )
        let geminiData = GeminiClient.requestBody(for: forcedTool, provider: carbon)
        let geminiBody = try JSONDecoder().decode(JSONValue.self, from: geminiData)
        #expect(geminiBody["generationConfig"]?["thinkingConfig"]?["thinkingLevel"] == nil)
        #expect(!(String(data: geminiData, encoding: .utf8) ?? "").contains("MINIMAL"))

        let astraResponses = ProviderSetting(kind: .openAICompatible, model: "gpt-6.3-astra", preset: .openAI, wireProtocol: .responses)
        let astraChat = ProviderSetting(kind: .openAICompatible, model: "openai/gpt-6.3-astra", preset: .openAI, wireProtocol: .chatCompletions)
        let sol = ProviderSetting(kind: .openAICompatible, model: "gpt-6-sol", preset: .openAI, wireProtocol: .responses)
        let luna = ProviderSetting(kind: .openAICompatible, model: "gpt-6-luna", preset: .custom, wireProtocol: .chatCompletions)
        #expect(astraResponses.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh, .max])
        #expect(astraChat.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(sol.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(luna.thinkingCapability.selectableLevels == [.off, .low, .medium, .high, .xhigh])

        for wire in OpenAIWireProtocol.allCases {
            let gateway = ProviderSetting(kind: .openAICompatible, model: "deepseek-v4.1-flash", preset: .custom, wireProtocol: wire)
            #expect(gateway.thinkingCapability.selectableLevels == [.off, .low, .high, .max])
        }

        let deepSeekAnthropic = ProviderSetting(kind: .deepseek, model: "deepseek-v4.1-flash", wireProtocol: .anthropicMessages)
        #expect(deepSeekAnthropic.thinkingCapability.wireFormat == .anthropicAdaptive)
        #expect(deepSeekAnthropic.thinkingCapability.selectableLevels == [.off, .low, .high, .max])

        let routerOff = ProviderSetting(kind: .openRouter, model: "openrouter-model", thinkingLevel: .off)
        #expect(routerOff.thinkingCapability.selectableLevels == [.off] + ThinkingLevel.fullOnLadder)
        let routerBody = try JSONDecoder().decode(
            JSONValue.self,
            from: LLMRequest(model: "openrouter-model", messages: [.user("hi")], stream: false).jsonBody(provider: routerOff)
        )
        #expect(routerBody["reasoning"]?["enabled"]?.boolValue == false)
        #expect(routerBody["reasoning"]?["effort"] == nil)
    }

    @Test("ModelThinkingCache 按服务商整包替换、跨服务商隔离并原子落盘重载")
    func modelThinkingCachePersistence() async throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        let cacheURL = dir.appendingPathComponent("trama_model_thinking_specs.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let current = RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high], canDisable: true)
        let retired = RemoteThinkingSpec(supportsReasoning: false, levels: nil, canDisable: nil)
        let other = RemoteThinkingSpec(supportsReasoning: true, levels: [.medium], canDisable: false)

        cache.recordBatch(providerID: "provider-a", specs: ["old-model": retired, "drop-model": retired])
        cache.record(providerID: "provider-a", model: "kept-model", spec: current)
        cache.recordBatch(providerID: "provider-b", specs: ["other-model": other])
        #expect(cache.spec(providerID: "provider-a", model: "old-model") == retired)
        #expect(cache.spec(providerID: "provider-a", model: "kept-model") == current)

        cache.recordBatch(
            providerID: "provider-a",
            specs: ["new-model": current],
            contextWindows: ["new-model": 500_000]
        )
        #expect(cache.spec(providerID: "provider-a", model: "new-model") == current)
        #expect(cache.contextWindow(providerID: "provider-a", model: "new-model") == 500_000)
        #expect(cache.spec(providerID: "provider-a", model: "old-model") == nil)
        #expect(cache.spec(providerID: "provider-a", model: "drop-model") == nil)
        #expect(cache.spec(providerID: "provider-a", model: "kept-model") == nil)
        #expect(cache.spec(providerID: "provider-b", model: "other-model") == other)
        #expect(cache.hasCachedSpecs(providerID: "provider-b"))

        let deadline = ContinuousClock.now + .seconds(3)
        var persisted = false
        while ContinuousClock.now < deadline {
            let probe = ModelThinkingCache(fileURL: cacheURL)
            if probe.spec(providerID: "provider-a", model: "new-model") == current,
               probe.contextWindow(providerID: "provider-a", model: "new-model") == 500_000,
               probe.spec(providerID: "provider-b", model: "other-model") == other,
               probe.spec(providerID: "provider-a", model: "old-model") == nil {
                persisted = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(persisted)

        let reloaded = ModelThinkingCache(fileURL: cacheURL)
        #expect(reloaded.spec(providerID: "provider-a", model: "new-model") == current)
        #expect(reloaded.contextWindow(providerID: "provider-a", model: "new-model") == 500_000)
        #expect(reloaded.spec(providerID: "provider-a", model: "old-model") == nil)
        #expect(reloaded.spec(providerID: "provider-b", model: "other-model") == other)
    }

    @Test("上游 /models 下发的上下文窗口优先于本地兜底表")
    func remoteModelContextWindowOverridesFallback() throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        let openAIJSON = """
        {
          "data": [
            { "id": "custom/long-model", "context_length": 524288 },
            { "id": "anthropic/claude-custom", "max_input_tokens": 200000 }
          ]
        }
        """.data(using: .utf8)!
        _ = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: openAIJSON,
            providerID: "ctx-openai",
            cache: cache
        )
        let customProvider = ProviderSetting(id: "ctx-openai", kind: .openRouter, model: "custom/long-model")
        #expect(customProvider.resolvedContextWindow(cache: cache) == 524_288)
        let anthropicCustom = ProviderSetting(id: "ctx-openai", kind: .openRouter, model: "anthropic/claude-custom")
        #expect(anthropicCustom.resolvedContextWindow(cache: cache) == 200_000)

        let geminiJSON = """
        {
          "models": [
            { "name": "models/gemini-custom", "inputTokenLimit": 2097152 }
          ]
        }
        """.data(using: .utf8)!
        _ = try RemoteModelMetadataExtractor.parseGeminiModels(
            from: geminiJSON,
            providerID: "ctx-gemini",
            cache: cache
        )
        let geminiProvider = ProviderSetting(id: "ctx-gemini", kind: .gemini, model: "gemini-custom")
        #expect(geminiProvider.resolvedContextWindow(cache: cache) == 2_097_152)

        let uncached = ProviderSetting(id: "ctx-missing", kind: .openAICompatible, model: "brand-new-unknown-model")
        #expect(uncached.resolvedContextWindow(cache: cache) == 128_000)
    }
}
