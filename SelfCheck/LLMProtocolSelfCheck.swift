import CoreLLMKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runLLMProtocolChecks() {
        // 流式 <think>...</think> 剥离状态机与原生客户端请求体协议验证
        check("llm.thinkTagStreamSplitter") {
            var inlineSplitter = ThinkTagStreamSplitter()
            let iEvents = inlineSplitter.push("<th") + inlineSplitter.push("ink>思考</think>\r\n正文")
                + inlineSplitter.finish()
            let inlineReasoning = iEvents.compactMap {
                if case .reasoning(let s) = $0 { return s }
                return nil
            }.joined()
            let inlineProse = iEvents.compactMap {
                if case .delta(let s) = $0 { return s }
                return nil
            }.joined()
            try expect(
                inlineReasoning == "思考" && inlineProse == "正文",
                "普通流式遇到 <think>...</think> 应自动剥离进 reasoning"
            )

            let nonStreamSplit = ThinkTagStreamSplitter.stripThinkTags(
                from: "<think>\n内部推演</think>\n真正正文内容"
            )
            try expect(
                nonStreamSplit.reasoning == "内部推演" && nonStreamSplit.prose == "真正正文内容",
                "非流式 stripThinkTags 应剥离 <think> 与正文"
            )

            // 独立 Gemini 原生客户端协议与 baseURL 规范化自检
            let normalizedGeminiURL = GeminiClient.normalizedBaseURL(
                "https://generativelanguage.googleapis.com/v1beta/"
            )
            try expect(
                normalizedGeminiURL == "https://generativelanguage.googleapis.com"
                    && ProviderKind.gemini.defaultBaseURL == "https://generativelanguage.googleapis.com"
                    && ModelCatalog.latest(for: .gemini) == "gemini-4-carbon",
                "Gemini 独立服务商的域名规范化与默认模型应正确"
            )
            let geminiBody = GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句"), .assistant("回复")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048
                ),
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .high)
            )
            let geminiJSON = String(data: geminiBody, encoding: .utf8) ?? ""
            try expect(
                geminiJSON.contains("\"systemInstruction\"")
                    && geminiJSON.contains("\"model\"")
                    && geminiJSON.contains("\"thinkingConfig\""),
                "Gemini 原生请求体应包含 systemInstruction、model 角色与 thinkingConfig"
            )
            return "ThinkTagStreamSplitter / Gemini 原生协议 ok"
        }

        // 2026.10-11 旗舰模型 KV 缓存线缆协议对齐
        check("llm.flagshipKVCacheProtocol") {
            let responsesRequest = LLMRequest(
                model: "gpt-6.2",
                messages: [.system("STATIC_SYSTEM_PREFIX"), .user("question")],
                stream: false,
                temperature: 0.4,
                maxTokens: 256,
                ephemeralTailInstruction: "TAIL_INSTRUCTION",
                promptCacheKey: "trama-book-fixed"
            )
            let responsesProvider = ProviderSetting(
                kind: .openAICompatible,
                model: "gpt-6.2",
                wireProtocol: .responses
            )
            let responsesData = OpenAIResponsesClient.requestBody(
                for: responsesRequest,
                provider: responsesProvider
            )
            let responsesObj = try JSONSerialization.jsonObject(with: responsesData) as? [String: Any] ?? [:]
            let input = responsesObj["input"] as? [[String: Any]] ?? []
            let firstItem = input.first ?? [:]
            let firstContent = firstItem["content"] as? [[String: Any]] ?? []
            try expect(
                firstItem["role"] as? String == "developer"
                    && firstContent.first?["text"] as? String == "STATIC_SYSTEM_PREFIX"
                    && responsesObj["instructions"] as? String == "TAIL_INSTRUCTION"
                    && responsesObj["prompt_cache_key"] as? String == "trama-book-fixed",
                "Responses 请求体应以 developer input[0] 承载静态系统前缀，并发送临时 instructions 与 prompt_cache_key"
            )
            let plainResponses = OpenAIResponsesClient.requestBody(
                for: LLMRequest(
                    model: "gpt-6.2",
                    messages: [.system("STATIC_ONLY"), .user("hello")],
                    stream: false
                ),
                provider: responsesProvider
            )
            let plainObj = try JSONSerialization.jsonObject(with: plainResponses) as? [String: Any] ?? [:]
            try expect(plainObj["instructions"] == nil, "无临时尾部指令时不应发送顶层 instructions")

            let longSystem = String(repeating: "雨", count: 520)
            let anthropicData = AnthropicClient.requestBody(
                for: LLMRequest(
                    model: "claude-opus-5-5",
                    messages: [.system(longSystem), .user("后续")],
                    stream: false,
                    extendedCacheTTL: true
                ),
                provider: ProviderSetting(kind: .anthropic, model: "claude-opus-5-5")
            )
            let anthropicObj = try JSONSerialization.jsonObject(with: anthropicData) as? [String: Any] ?? [:]
            let systemBlocks = anthropicObj["system"] as? [[String: Any]] ?? []
            let cacheControl = systemBlocks.first?["cache_control"] as? [String: Any]
            try expect(
                AnthropicClient.minimumCacheTokens == 512
                    && TokenEstimator.estimate(longSystem) >= 512
                    && TokenEstimator.estimate(longSystem) < 1024
                    && cacheControl?["type"] as? String == "ephemeral"
                    && cacheControl?["ttl"] as? String == "1h",
                "Anthropic 应在 512 tokens 挂断点，并在 extendedCacheTTL 开启时使用 1h TTL"
            )

            let geminiData = GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048
                ),
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .high)
            )
            let geminiObj = try JSONSerialization.jsonObject(with: geminiData) as? [String: Any] ?? [:]
            let generationConfig = geminiObj["generationConfig"] as? [String: Any] ?? [:]
            let systemInstruction = geminiObj["systemInstruction"] as? [String: Any] ?? [:]
            let systemParts = systemInstruction["parts"] as? [[String: Any]] ?? []
            try expect(
                generationConfig["temperature"] == nil
                    && generationConfig["thinkingConfig"] != nil
                    && systemParts.first?["text"] as? String == "系统设定"
                    && geminiObj["cachedContent"] == nil,
                "Gemini 4 开启思考时应省略 temperature、附带 thinkingConfig，并直接发送 systemInstruction"
            )
            let geminiNoThinkingData = GeminiClient.requestBody(
                for: LLMRequest(
                    model: "gemini-4-carbon",
                    messages: [.system("系统设定"), .user("第一句")],
                    stream: true,
                    temperature: 0.7,
                    maxTokens: 2048,
                    omitThinking: true
                ),
                provider: ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .high)
            )
            let geminiNoThinkingObj = try JSONSerialization.jsonObject(
                with: geminiNoThinkingData
            ) as? [String: Any] ?? [:]
            let noThinkingConfig = geminiNoThinkingObj["generationConfig"] as? [String: Any] ?? [:]
            try expect(
                noThinkingConfig["temperature"] != nil
                    && noThinkingConfig["thinkingConfig"] == nil,
                "Gemini 省略思考时应发送 temperature 且不附带 thinkingConfig"
            )
            return "Responses developer prefix + Anthropic 512/1h + Gemini 隐式缓存与温度策略 ok"
        }

        // 思考档位短标题须覆盖 7 级且全部非空
        check("settings.thinkingLevelShortTitle") {
            let levels = ThinkingLevel.allCases
            let titles = levels.map(\.shortTitle)
            try expect(
                levels.count == 7
                    && levels == [.off, .minimal, .low, .medium, .high, .xhigh, .max]
                    && titles.allSatisfy {
                        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    && Set(titles).count == levels.count,
                "ThinkingLevel.allCases 应覆盖 7 级且每级 shortTitle 非空且唯一"
            )
            return "7 级思考档位 shortTitle ok"
        }

        // 码点权重与 CharacterSet.whitespacesAndNewlines 对齐，消息切片估算与数组一致
        check("llm.tokenEstimatorScalarsAndSlices") {
            let whitespaceValues: [UInt32] = [
                0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D,
                0x0085, 0x00A0, 0x1680,
                0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005,
                0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
                0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
            ]
            let nonWhitespaceValues: [UInt32] = [
                0x200B, 0x200C, 0x200D, 0xFEFF,
                0x21, 0x2E, 0x2C,
                0xFF0C, 0x3002, 0xFF01, 0xFF1F, 0x201C, 0x201D,
            ]
            let whitespaceScalars = whitespaceValues.compactMap { Unicode.Scalar($0) }
            let nonWhitespaceScalars = nonWhitespaceValues.compactMap { Unicode.Scalar($0) }
            let matchesCharacterSet = (whitespaceScalars + nonWhitespaceScalars)
                .filter { $0.value != 0x200B }
                .allSatisfy { scalar in
                    let isWhitespace = CharacterSet.whitespacesAndNewlines.contains(scalar)
                    return (TokenEstimator.weight(of: scalar) == 0.2) == isWhitespace
                }
            let whitespaceExact = whitespaceScalars.allSatisfy {
                TokenEstimator.weight(of: $0) == 0.2
            }
            let nonWhitespaceExact = nonWhitespaceScalars.allSatisfy {
                TokenEstimator.weight(of: $0) == 0.6
            }
            try expect(
                whitespaceScalars.count == 25
                    && matchesCharacterSet
                    && whitespaceExact
                    && nonWhitespaceExact,
                "TokenEstimator.weight 对 25 个空白码点、零宽字符与中英文标点须与 CharacterSet.whitespacesAndNewlines 一致"
            )

            let messages: [LLMMessage] = [
                .system("系统前缀，保留缓存。"),
                .user("雨夜码头，灯火未熄！"),
                .assistant("他合上账册，望向窗外。"),
                .toolResult(callID: "tc_1", content: "第三页：盐引去向不明。"),
                .user("继续写。"),
            ]
            let slice = messages[1...]
            let sliceTokens = TokenEstimator.estimate(messages: slice)
            let arrayTokens = TokenEstimator.estimate(messages: Array(slice))
            let fullTokens = TokenEstimator.estimate(messages: messages)
            try expect(
                sliceTokens == arrayTokens
                    && TokenEstimator.estimate(messages: messages[...]) == fullTokens
                    && sliceTokens < fullTokens,
                "TokenEstimator.estimate(messages:) 对 ArraySlice 与数组应返回完全一致的估算值"
            )
            return "码点权重 25 项一致 / ArraySlice 与数组估算一致 ok"
        }

        // ModelThinkingCache 临时文件实例：整包替换仅清理同服务商，后台落盘后可重载恢复
        check("llm.modelThinkingCachePersistence") {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("model-thinking-cache-\(UUID().uuidString)")
            let cacheURL = directory.appendingPathComponent("trama_model_thinking_specs.json")
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )

            let cache = ModelThinkingCache(fileURL: cacheURL)
            let current = RemoteThinkingSpec(
                supportsReasoning: true,
                levels: [.low, .high],
                canDisable: true
            )
            let retired = RemoteThinkingSpec(
                supportsReasoning: false,
                levels: nil,
                canDisable: nil
            )
            let other = RemoteThinkingSpec(
                supportsReasoning: true,
                levels: [.medium],
                canDisable: false
            )

            cache.recordBatch(
                providerID: "provider-a",
                specs: ["old-model": retired, "drop-model": retired]
            )
            cache.record(providerID: "provider-a", model: "kept-model", spec: current)
            cache.recordBatch(providerID: "provider-b", specs: ["other-model": other])
            try expect(
                cache.spec(providerID: "provider-a", model: "old-model") == retired
                    && cache.spec(providerID: "provider-a", model: "kept-model") == current,
                "record 应增量写入并保留同服务商其他模型"
            )

            cache.recordBatch(providerID: "provider-a", specs: ["new-model": current])
            try expect(
                cache.spec(providerID: "provider-a", model: "new-model") == current
                    && cache.spec(providerID: "provider-a", model: "old-model") == nil
                    && cache.spec(providerID: "provider-a", model: "drop-model") == nil
                    && cache.spec(providerID: "provider-a", model: "kept-model") == nil,
                "recordBatch 默认整包替换应清除同 providerID 前缀下的旧模型条目"
            )
            try expect(
                cache.spec(providerID: "provider-b", model: "other-model") == other
                    && cache.hasCachedSpecs(providerID: "provider-b"),
                "替换 provider-a 快照不得影响其他 providerID 的缓存"
            )

            let expectedSnapshot: [String: RemoteThinkingSpec] = [
                "provider-a|new-model": current,
                "provider-b|other-model": other,
            ]
            let deadline = Date().addingTimeInterval(3)
            var persisted = false
            while Date() < deadline {
                if let data = try? Data(contentsOf: cacheURL),
                   let decoded = try? JSONDecoder().decode(
                       [String: RemoteThinkingSpec].self,
                       from: data
                   ),
                   decoded == expectedSnapshot {
                    persisted = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            try expect(
                persisted,
                "ModelThinkingCache 应通过后台串行队列将最新快照原子落盘到缓存文件"
            )

            let reloaded = ModelThinkingCache(fileURL: cacheURL)
            try expect(
                reloaded.spec(providerID: "provider-a", model: "new-model") == current
                    && reloaded.spec(providerID: "provider-a", model: "old-model") == nil
                    && reloaded.spec(providerID: "provider-b", model: "other-model") == other,
                "从同一缓存文件重新初始化应恢复最新快照且不复活已下线模型"
            )
            return "ModelThinkingCache 文件快照 / 跨服务商隔离 / 重载恢复 ok"
        }
    }
}
#endif
