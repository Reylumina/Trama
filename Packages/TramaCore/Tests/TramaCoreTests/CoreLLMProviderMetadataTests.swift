@testable import CoreLLMKit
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
            omitThinking: false
        )
        #expect(minimal.geminiWireLevel == "MINIMAL")
    }

    @Test("各服务商思考档位编码矩阵、显式关闭覆盖与不可关闭归一化")
    func thinkingCapabilityMatrixAcrossProviders() throws {
        let base = LLMRequest(model: "m", messages: [.user("hi")], stream: false)
        func body(_ request: LLMRequest, provider: ProviderSetting) throws -> JSONValue {
            try JSONDecoder().decode(
                JSONValue.self,
                from: OpenAICompatibleClient.requestBody(for: request, provider: provider)
            )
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

        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        let zaiProvider = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .zai)
        #expect(zaiProvider.effectiveThinkingLevel(cache: cache) == .low)
        #expect(!zaiProvider.thinkingCapability(cache: cache).selectableLevels.contains(.off))

        let miniMaxOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .miniMax)
        #expect(miniMaxOff.effectiveThinkingLevel(cache: cache) == .low)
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
        #expect(!kimiAnthropic.thinkingCapability(cache: cache).isSupported)
    }

    @Test("上游 /models 思考元数据（OpenRouter / Anthropic / 动态端点）覆盖本地回退")
    func upstreamMetadataOverridesFallback() throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dynamicJSON = """
        {
          "data": [
            { "id": "dyn-reasoning", "thinking_levels": ["low", "high"] },
            { "id": "dyn-plain", "supported_parameters": ["temperature", "max_tokens"] },
            { "id": "gpt-4o-mini", "enabled": true, "supported": true }
          ]
        }
        """.data(using: .utf8)!
        let parsed = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: dynamicJSON)
        #expect(parsed.ids == ["dyn-plain", "dyn-reasoning", "gpt-4o-mini"])
        #expect(parsed.specs["gpt-4o-mini"] == nil)
        #expect(!cache.hasCachedSpecs(providerID: "dyn-p"))
        cache.recordBatch(providerID: "dyn-p", specs: parsed.specs, contextWindows: parsed.contextWindows)
        let dynReasoning = ProviderSetting(id: "dyn-p", kind: .openAICompatible, model: "dyn-reasoning", thinkingLevel: .medium)
        #expect(dynReasoning.thinkingCapability(for: "dyn-reasoning", cache: cache).selectableLevels == [.off, .low, .high])
        let dynPlain = ProviderSetting(id: "dyn-p", kind: .openAICompatible, model: "dyn-plain", thinkingLevel: .high)
        #expect(!dynPlain.thinkingCapability(for: "dyn-plain", cache: cache).isSupported)

        let routerJSON = #"{"data":[{"id":"or-mandatory","reasoning":{"mandatory":true,"supported_efforts":["max","high","low"]}},{"id":"or-minimal","reasoning":{"supported_efforts":["minimal","high"]}},{"id":"or-bare-mandatory","mandatory":true}]}"#.data(using: .utf8)!
        let routerParsed = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: routerJSON)
        cache.recordBatch(providerID: "or-p", specs: routerParsed.specs, contextWindows: routerParsed.contextWindows)
        #expect(routerParsed.ids == ["or-bare-mandatory", "or-mandatory", "or-minimal"])
        #expect(cache.hasCachedSpecs(providerID: "or-p"))
        #expect(!cache.hasCachedSpecs(providerID: "missing-p"))

        let mandatory = cache.spec(providerID: "or-p", model: "or-mandatory")
        #expect(mandatory == RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high, .max], canDisable: false))
        let minimal = cache.spec(providerID: "or-p", model: "or-minimal")
        #expect(minimal == RemoteThinkingSpec(supportsReasoning: true, levels: [.minimal, .high], canDisable: nil))
        let bare = ProviderSetting(id: "or-p", kind: .openRouter, model: "or-bare-mandatory", thinkingLevel: .off)
        #expect(bare.thinkingCapability(for: "or-bare-mandatory", cache: cache).selectableLevels == ThinkingLevel.fullOnLadder)

        let anthropicJSON = #"{"data":[{"id":"claude-opus-5-6","capabilities":{"thinking":{"supported":true,"types":{"disabled":{"supported":false}}},"effort":{"low":{"supported":true},"high":{"supported":true},"xhigh":{"supported":false}}}}]}"#.data(using: .utf8)!
        let anthropicParsed = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: anthropicJSON)
        cache.recordBatch(providerID: "anth-p", specs: anthropicParsed.specs, contextWindows: anthropicParsed.contextWindows)
        let claude = ProviderSetting(id: "anth-p", kind: .anthropic, model: "claude-opus-5-6", thinkingLevel: .off)
        #expect(claude.thinkingCapability(for: "claude-opus-5-6", cache: cache).selectableLevels == [.low, .high])
    }

    @Test("活跃旗舰模型思考档位回退（Gemini 4 / GPT-6 / DeepSeek / OpenRouter）")
    func activeModelThinkingFallback() throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        let carbon = ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .off)
        #expect(carbon.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high])
        #expect(carbon.thinkingCapability(cache: cache).normalize(.off) == .low)
        #expect(carbon.thinkingCapability(cache: cache).normalize(.xhigh) == .high)

        let neon = ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .off)
        let helium = ProviderSetting(kind: .gemini, model: "gemini-helium", thinkingLevel: .off)
        #expect(neon.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(helium.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high, .xhigh])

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
        #expect(astraResponses.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high, .xhigh, .max])
        #expect(astraChat.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(sol.thinkingCapability(cache: cache).selectableLevels == [.low, .medium, .high, .xhigh])
        #expect(luna.thinkingCapability(cache: cache).selectableLevels == [.off, .low, .medium, .high, .xhigh])

        for wire in OpenAIWireProtocol.allCases {
            let gateway = ProviderSetting(kind: .openAICompatible, model: "deepseek-v4.1-flash", preset: .custom, wireProtocol: wire)
            #expect(gateway.thinkingCapability(cache: cache).selectableLevels == [.off, .low, .high, .max])
        }

        let deepSeekAnthropic = ProviderSetting(kind: .deepseek, model: "deepseek-v4.1-flash", wireProtocol: .anthropicMessages)
        #expect(deepSeekAnthropic.thinkingCapability(cache: cache).wireFormat == .anthropicAdaptive)
        #expect(deepSeekAnthropic.thinkingCapability(cache: cache).selectableLevels == [.off, .low, .high, .max])

        let routerOff = ProviderSetting(kind: .openRouter, model: "openrouter-model", thinkingLevel: .off)
        #expect(routerOff.thinkingCapability(cache: cache).selectableLevels == [.off] + ThinkingLevel.fullOnLadder)
        let routerBody = try JSONDecoder().decode(
            JSONValue.self,
            from: OpenAICompatibleClient.requestBody(
                for: LLMRequest(model: "openrouter-model", messages: [.user("hi")], stream: false),
                provider: routerOff
            )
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

        await cache.flush()
        let reloaded = ModelThinkingCache(fileURL: cacheURL)
        #expect(reloaded.spec(providerID: "provider-a", model: "new-model") == current)
        #expect(reloaded.contextWindow(providerID: "provider-a", model: "new-model") == 500_000)
        #expect(reloaded.spec(providerID: "provider-a", model: "old-model") == nil)
        #expect(reloaded.spec(providerID: "provider-b", model: "other-model") == other)

        // 相同内容重复 replaceProvider: true 不应触发磁盘重写。
        let beforeMTime = try FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date
        try? await Task.sleep(for: .milliseconds(50))
        cache.recordBatch(
            providerID: "provider-a",
            specs: ["new-model": current],
            contextWindows: ["new-model": 500_000],
            replaceProvider: true
        )
        await cache.flush()
        let afterMTime = try FileManager.default.attributesOfItem(atPath: cacheURL.path)[.modificationDate] as? Date
        #expect(beforeMTime == afterMTime)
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
        let openAIParsed = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(from: openAIJSON)
        cache.recordBatch(
            providerID: "ctx-openai",
            specs: openAIParsed.specs,
            contextWindows: openAIParsed.contextWindows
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
        let geminiParsed = try RemoteModelMetadataExtractor.parseGeminiModels(from: geminiJSON)
        cache.recordBatch(
            providerID: "ctx-gemini",
            specs: geminiParsed.specs,
            contextWindows: geminiParsed.contextWindows
        )
        let geminiProvider = ProviderSetting(id: "ctx-gemini", kind: .gemini, model: "gemini-custom")
        #expect(geminiProvider.resolvedContextWindow(cache: cache) == 2_097_152)

        let uncached = ProviderSetting(id: "ctx-missing", kind: .openAICompatible, model: "brand-new-unknown-model")
        #expect(uncached.resolvedContextWindow(cache: cache) == 128_000)
    }

    @Test("ThinkingResolver.resolve 透传注入的 thinkingCache，不回落全局缓存")
    func thinkingResolverUsesInjectedCache() throws {
        let (cache, dir) = try Self.makeIsolatedCache()
        defer { try? FileManager.default.removeItem(at: dir) }

        cache.record(
            providerID: "iso-p",
            model: "custom-think",
            spec: RemoteThinkingSpec(supportsReasoning: true, levels: [.low, .high], canDisable: false)
        )
        let provider = ProviderSetting(
            id: "iso-p",
            kind: .openAICompatible,
            model: "custom-think",
            thinkingLevel: .off
        )
        let resolved = ThinkingResolver.resolve(
            intent: .inherit,
            provider: provider,
            model: "custom-think",
            thinkingCache: cache
        )
        #expect(resolved.level == .low)
    }

    @Test(
        "ModelContextCatalog 返回现役模型与未知模型的本地兜底上下文窗口",
        arguments: [
            ("deepseek-flash", 128_000),
            ("gpt-6.3-astra", 400_000),
            ("claude-opus-5-6", 200_000),
            ("gemini-4-neon", 1_000_000),
            ("gemini-2.5-pro", 1_000_000),
            ("claude-sonnet-4", 200_000),
            ("gpt-4.1", 400_000),
            ("gpt-4o-mini", 128_000),
            ("deepseek-chat", 128_000),
            ("qwen3-max", 128_000),
            ("qwen4-max", 128_000),
            ("glm-5.4", 128_000),
            ("kimi-k3.1-pro", 128_000),
            ("minimax-m4", 128_000),
            ("unknown-model", 128_000),
        ]
    )
    func modelContextCatalogFallbackWindows(model: String, expected: Int) {
        #expect(ModelContextCatalog.contextWindow(for: model) == expected)
    }

    @Test("DeepSeek 自定义代理保留 wireBaseURL 且 ProviderBrand 严格匹配预设")
    func deepSeekCustomProxyAndPresetMatching() {
        let customProxy = ProviderSetting(
            kind: .deepseek,
            baseURL: "https://proxy.example.com/deepseek/v1",
            wireProtocol: .anthropicMessages
        )
        #expect(customProxy.wireBaseURL == "https://proxy.example.com/deepseek/v1")

        let defaultDeepSeek = ProviderSetting(
            kind: .deepseek,
            baseURL: "https://api.deepseek.com",
            wireProtocol: .anthropicMessages
        )
        #expect(defaultDeepSeek.wireBaseURL == "https://api.deepseek.com/anthropic")

        #expect(ProviderBrand.matchingPreset(baseURL: "https://api.z.ai/api/paas/v4") == .zai)
        #expect(ProviderBrand.matchingPreset(baseURL: "https://opencode.ai/inference/gold/openai/v1") == nil)
        #expect(ProviderBrand.matchingPreset(baseURL: "https://opencode.ai/inference/go/openai/v1") == .openCodeGo)
    }

    @Test("ModelFamilyDialect 避免 o1 子串误判并识别 gpt-6 系列")
    func modelFamilyDialectBoundaries() {
        #expect(ModelFamilyDialect(model: "mistral-nemo12b") != .openAIReasoning)
        #expect(ModelFamilyDialect(model: "audio1-transcribe") != .openAIReasoning)
        #expect(ModelFamilyDialect(model: "zero1-chat") != .openAIReasoning)
        #expect(ModelFamilyDialect(model: "o1-mini") == .openAIReasoning)
        #expect(ModelFamilyDialect(model: "openai/o3") == .openAIReasoning)
        #expect(ModelFamilyDialect(model: "o4-preview") == .openAIReasoning)
        #expect(ModelFamilyDialect(model: "gpt-6-sol") == .openAIGenerative)
        #expect(ModelContextCatalog.knownContextWindow(for: "gpt-6-astra") == 400_000)
    }

    @Test("RemoteModelMetadataExtractor 容忍畸形的可选元数据字段")
    func resilientRemoteModelMetadata() throws {
        let json = """
        {
          "data": [
            {
              "id": "good-model",
              "context_length": "128000",
              "capabilities": ["chat"],
              "reasoning": "unsupported-string"
            },
            {
              "id": "rich-model",
              "context_length": 200000,
              "supported_parameters": ["reasoning"],
              "reasoning": { "mandatory": false, "supported_efforts": ["low", "high"] }
            }
          ]
        }
        """
        let extracted = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
            from: Data(json.utf8)
        )
        #expect(extracted.ids == ["good-model", "rich-model"])
        #expect(extracted.specs["good-model"] == nil)
        #expect(extracted.contextWindows["rich-model"] == 200_000)
        #expect(extracted.specs["rich-model"]?.supportsReasoning == true)
    }
}
