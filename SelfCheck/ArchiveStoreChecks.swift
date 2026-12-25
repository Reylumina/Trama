import CoreLLMKit
import CoreNarrativeKit
#if DEBUG
import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

extension SelfCheck {
    @MainActor
    static func runArchiveAndStoreChecks() {
        // 分段要带准确的全文码点范围
        check("world.chunkRanges") {
            let line = "第一卷 雨夜\n她把伞收起来，走进书店。\n\n"
            let source = String(repeating: line, count: 12)
            let chunks = WorldDigest.chunks(of: source, tokenBudget: 24, overlapTokens: 6)
            try expect(chunks.count > 1, "测试正文应被切成多段")
            let scalars = Array(source.unicodeScalars)
            for chunk in chunks {
                try expect(
                    chunk.startCodePoint >= 0
                        && chunk.endCodePoint <= scalars.count
                        && chunk.startCodePoint < chunk.endCodePoint,
                    "码点范围越界：\(chunk.startCodePoint)..<\(chunk.endCodePoint)"
                )
                var view = String.UnicodeScalarView()
                for scalar in scalars[chunk.startCodePoint..<chunk.endCodePoint] {
                    view.append(scalar)
                }
                let slice = String(view)
                try expect(slice == chunk.text, "码点范围与段文本不一致")
            }
            try expect(chunks.first?.startCodePoint == 0, "首段起点应为 0")
            try expect(
                chunks.last?.endCodePoint == scalars.count,
                "末段终点应为全文字数"
            )
            return "\(chunks.count) 段范围 ok"
        }

        // 哈希字段使用完整 SHA-256（64 hex）
        check("hash.sha256") {
            let hash = ContentHash.of("abc")
            try expect(
                hash == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                "SHA-256 向量不对：\(hash)"
            )
            return "SHA-256 64hex ok"
        }

        // 导出往返：消息多版本与叙事文风笔记不能丢失
        check("archive.roundTripVariants") {
            var payload = ProjectPayload()
            var message = ChatMessage(id: "m-roundtrip", role: .assistant, content: "v0")
            message.variants = ["v0", "v1", "v2"]
            message.selectedVariant = 1
            payload.messages = [message]
            var narrative = NarrativeState(storyGraph: StoryGraph.makeInitial())
            narrative.preservedStyle.styleNotes = "STYLE_NOTE"
            let project = Project(id: "roundtrip", title: "往返")
            let backup = Archive.ProjectBackup(
                project: project,
                payload: payload,
                universeEntries: [],
                narrative: narrative
            )
            let data = try Archive.makeFullArchive(
                settings: AppSettings(),
                projects: [backup],
                activeProjectID: project.id
            )
            let reopened = try Archive.readFullBackup(data)
            let restored = reopened.projects[0].payload
            try expect(
                restored.messages.first?.variants == ["v0", "v1", "v2"],
                "导出后消息版本丢失：\(restored.messages.first?.variants ?? [])"
            )
            try expect(
                restored.messages.first?.selectedVariant == 1,
                "导出后选中版本错位：\(restored.messages.first?.selectedVariant ?? -1)"
            )
            try expect(
                reopened.projects[0].narrative?.preservedStyle.styleNotes == "STYLE_NOTE",
                "导出后文风笔记丢失"
            )
            return "消息多版本 / 文风笔记往返 ok"
        }

        // 解码失败需明确指出缺失的具体键名
        check("archive.decodeDetail") {
            let brokenJSON = #"{"format":"trama-full-backup","version":2,"compression":"none","createdAt":1,"payload":{"formatVersion":2,"createdAt":1,"settings":{},"activeProjectId":""}}"#
            do {
                _ = try Archive.openAny(Data(brokenJSON.utf8))
                throw Failure(message: "缺 projects 的存档不应导入成功")
            } catch let error as ArchiveError {
                let message = error.errorDescription ?? ""
                try expect(message.contains("projects"),
                           "错误信息应带缺失键名 projects，实际：\(message)")
                return message
            }
        }

        // 局部设置备份（仅含可移植键）应可解码，并在合并时保留本机字段
        check("archive.partialSettingsImport") {
            let partialJSON = """
            {
              "format": "trama-full-backup",
              "version": 2,
              "compression": "none",
              "createdAt": 1,
              "payload": {
                "formatVersion": 2,
                "createdAt": 1,
                "settings": {
                  "globalPreset": "PARTIAL_PRESET",
                  "inputBudgetTokens": 65536,
                  "skills": [
                    {
                      "id": "partial-skill",
                      "name": "局部技能",
                      "content": "局部技能内容",
                      "enabled": true
                    }
                  ]
                },
                "projects": [],
                "activeProjectId": ""
              }
            }
            """
            let backup = try Archive.readFullBackup(Data(partialJSON.utf8))
            try expect(
                backup.settings.providers.isEmpty,
                "缺省 providers 不应生成默认供应方"
            )
            try expect(
                backup.settingsKeyNames == ["globalPreset", "inputBudgetTokens", "skills"],
                "settingsKeyNames 只应包含存档实际键，实际：\(backup.settingsKeyNames)"
            )
            try expect(
                backup.settings.globalPreset == "PARTIAL_PRESET",
                "globalPreset 未解码"
            )
            try expect(
                backup.settings.inputBudgetTokens == 65_536,
                "inputBudgetTokens 未解码：\(backup.settings.inputBudgetTokens)"
            )
            try expect(
                backup.settings.skills.map(\.id) == ["partial-skill"],
                "skills 未解码：\(backup.settings.skills.map(\.id))"
            )

            let localProvider = ProviderSetting(kind: .deepseek)
            var local = AppSettings(providers: [localProvider])
            local.theme = .dark
            local.streamByDefault = false
            local.globalPreset = "LOCAL_PRESET"
            local.inputBudgetTokens = 12_345

            let merged = Archive.mergeSettings(
                backup.settings,
                into: local,
                archivedKeys: backup.settingsKeyNames
            )
            try expect(
                merged.providers.map(\.id) == [localProvider.id],
                "合并后本机 providers 丢失"
            )
            try expect(merged.theme == .dark, "合并后本机 theme 被覆盖")
            try expect(!merged.streamByDefault, "合并后本机 streamByDefault 被覆盖")
            try expect(merged.globalPreset == "PARTIAL_PRESET", "存档 globalPreset 未生效")
            try expect(
                merged.inputBudgetTokens == 65_536,
                "存档 inputBudgetTokens 未生效：\(merged.inputBudgetTokens)"
            )
            try expect(
                merged.skills.map(\.id) == ["partial-skill"],
                "存档 skills 未生效：\(merged.skills.map(\.id))"
            )
            return "局部设置解码 / settingsKeyNames / 合并保留本机字段 ok"
        }

        // 思考档位与能力矩阵（按服务商与协议模式精确映射、禁止越界与互斥约束）
        check("llm.thinkingLevel") {
            let base = LLMRequest(model: "m", messages: [.user("hi")], stream: false)

            func body(
                _ request: LLMRequest,
                provider: ProviderSetting
            ) throws -> [String: Any] {
                let data = request.jsonBody(provider: provider)
                return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            }

            let dsOff = ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .off)
            let off = try body(base, provider: dsOff)
            try expect((off["thinking"] as? [String: String])?["type"] == "disabled",
                       "DeepSeek 关闭时应发 thinking.disabled")
            try expect(off["reasoning_effort"] == nil, "关闭时不应发 reasoning_effort")

            let dsMax = ProviderSetting(kind: .deepseek, model: "m", thinkingLevel: .max)
            let deep = try body(base, provider: dsMax)
            try expect((deep["thinking"] as? [String: String])?["type"] == "enabled",
                       "DeepSeek 开启时应发 thinking.enabled")
            try expect(deep["reasoning_effort"] as? String == "max",
                       "DeepSeek 应发 reasoning_effort=max")

            let routerLow = ProviderSetting(kind: .openRouter, model: "m", thinkingLevel: .low)
            let router = try body(base, provider: routerLow)
            try expect((router["reasoning"] as? [String: String])?["effort"] == "low",
                       "OpenRouter 应发 reasoning.effort=low")
            try expect(router["reasoning_effort"] == nil,
                       "OpenRouter 不应同时发 reasoning_effort")

            let compatHigh = ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .high)
            let compat = try body(base, provider: compatHigh)
            try expect(compat["reasoning_effort"] as? String == "high",
                       "OpenAI 兼容应发 reasoning_effort=high")

            // 显式关闭思考时，即使把供应方档位设为最高也必须覆盖。
            let forcedOff = LLMRequest(
                model: "m",
                messages: [.user("hi")],
                stream: false,
                thinkingIntent: .disabled,
                failOnLength: true
            )
            let structured = try body(forcedOff, provider: dsMax)
            try expect(
                (structured["thinking"] as? [String: String])?["type"] == "disabled",
                "显式关闭时应覆盖供应方档位，关闭 thinking"
            )
            try expect(structured["reasoning_effort"] == nil,
                       "关闭 thinking 后不应再发 reasoning_effort")

            // 未知自定义端点关闭思考时不发送私有推理字段；Qwen 仅发 enable_thinking=false。
            let customOff = ProviderSetting(kind: .openAICompatible, model: "m", thinkingLevel: .off)
            let quiet = try body(base, provider: customOff)
            try expect(quiet["reasoning"] == nil && quiet["enable_thinking"] == nil && quiet["reasoning_effort"] == nil,
                       "未知自定义端点默认关闭思考不应追加推理字段")

            let qwenOff = ProviderSetting(kind: .openAICompatible, model: "qwen4-max", thinkingLevel: .off, preset: .qwen)
            let localOff = try body(base, provider: qwenOff)
            try expect(localOff["enable_thinking"] as? Bool == false,
                       "Qwen 关闭思考应发 enable_thinking=false")

            // GLM / Kimi 不可关闭，归一化最低为 low；Grok 最高为 xhigh。
            let zaiProvider = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .zai)
            try expect(zaiProvider.effectiveThinkingLevel == .low,
                       "智谱 GLM 内置思考最低应归一化为 low")
            try expect(!zaiProvider.thinkingCapability.selectableLevels.contains(.off),
                       "智谱 GLM 选项列表不应包含关闭")
            let grokMax = ProviderSetting(kind: .openAICompatible, thinkingLevel: .max, preset: .grok)
            try expect(grokMax.effectiveThinkingLevel == .xhigh,
                       "Grok 最高档位应归一化为 xhigh")

            let miniMaxOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .miniMax)
            try expect(miniMaxOff.effectiveThinkingLevel == .low,
                       "MiniMax 不可关闭思考，最低应归一化为 low")
            let miniMaxBody = try body(base, provider: miniMaxOff)
            try expect(miniMaxBody["reasoning_effort"] as? String == "low",
                       "MiniMax 最低档位应发送 reasoning_effort=low")

            let hunyuanOff = ProviderSetting(kind: .openAICompatible, thinkingLevel: .off, preset: .hunyuan)
            let hunyuanBody = try body(base, provider: hunyuanOff)
            try expect(hunyuanBody["reasoning_effort"] as? String == "no_think",
                       "混元关闭思考应发送 reasoning_effort=no_think")
            let hunyuanMed = ProviderSetting(kind: .openAICompatible, thinkingLevel: .medium, preset: .hunyuan)
            let hunyuanMedBody = try body(base, provider: hunyuanMed)
            try expect(hunyuanMedBody["reasoning_effort"] as? String == "medium",
                       "混元开启中档思考应发送 reasoning_effort=medium")

            let qwenXHigh = ProviderSetting(kind: .openAICompatible, thinkingLevel: .xhigh, preset: .qwen)
            let qwenBody = try body(base, provider: qwenXHigh)
            try expect(qwenBody["enable_thinking"] as? Bool == true
                       && qwenBody["reasoning_effort"] as? String == "xhigh",
                       "Qwen 开启超高档思考应同时发送 enable_thinking=true 与 reasoning_effort=xhigh")

            let kimiAnthropic = ProviderSetting(
                kind: .openAICompatible,
                thinkingLevel: .high,
                preset: .kimi,
                wireProtocol: .anthropicMessages
            )
            try expect(!kimiAnthropic.thinkingCapability.isSupported,
                       "Kimi Anthropic 模式由服务端固定控制，不应透传冲突字段")

            // 验证 /models 下发的推理档位与能力标志能动态覆盖默认档位。
            let dynamicJSON = """
            {
              "data": [
                { "id": "dyn-reasoning", "thinking_levels": ["low", "high"] },
                { "id": "dyn-plain", "supported_parameters": ["temperature", "max_tokens"] }
              ]
            }
            """.data(using: .utf8)!
            let dynamicID = "selfcheck-dynamic-provider"
            let parsedIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
                from: dynamicJSON,
                providerID: dynamicID
            )
            try expect(parsedIDs == ["dyn-plain", "dyn-reasoning"], "动态模型解析列表不匹配")
            let dynReasoning = ProviderSetting(
                id: dynamicID,
                kind: .openAICompatible,
                model: "dyn-reasoning",
                thinkingLevel: .medium
            )
            try expect(dynReasoning.thinkingCapability.selectableLevels == [.off, .low, .high],
                       "动态解析到的档位应直接驱动可选列表")
            let dynPlain = ProviderSetting(
                id: dynamicID,
                kind: .openAICompatible,
                model: "dyn-plain",
                thinkingLevel: .high
            )
            try expect(!dynPlain.thinkingCapability.isSupported,
                       "supported_parameters 不含 reasoning 时应标记为不支持思考")

            return "off/deep/router/compat/capability-matrix/dynamic-models ok"
        }

        check("llm.thinkingLadder") {
            try expect(
                ThinkingLevel.allCases == [.off, .minimal, .low, .medium, .high, .xhigh, .max],
                "思考档位应为 7 级阶梯"
            )
            try expect(
                ThinkingLevel.fullOnLadder == [.minimal, .low, .medium, .high, .xhigh, .max],
                "开启阶梯应包含 minimal"
            )
            try expect(
                ThinkingLevel.off.rank == 0
                    && ThinkingLevel.minimal.rank == 1
                    && ThinkingLevel.low.rank == 2
                    && ThinkingLevel.max.rank == 6,
                "思考档位 rank 不一致"
            )
            let samples: [(String, ThinkingLevel?)] = [
                (" off ", .off), ("none", .off), ("DISABLED", .off), ("no_think", .off),
                ("minimal", .minimal), ("LOW", .low), ("medium", .medium),
                ("high", .high), ("xhigh", .xhigh), ("max", .max), ("unknown", nil),
            ]
            for (raw, expected) in samples {
                try expect(
                    ThinkingLevel.parse(raw) == expected,
                    "ThinkingLevel.parse(\(raw)) 结果错误"
                )
            }
            let minimal = ResolvedThinking(
                level: .minimal,
                wireFormat: .geminiThinkingConfig,
                constraints: ThinkingConstraints(),
                omitThinking: false,
                forceThinkingDisabledLiteral: false
            )
            try expect(minimal.geminiWireLevel == "MINIMAL", "minimal 应映射为 Gemini MINIMAL")
            return "7 级阶梯 / parse / Gemini 映射 ok"
        }

        // 上游 /models 元数据优先级：OpenRouter reasoning、Anthropic capabilities、批量缓存
        check("llm.metadataUpstream") {
            let routerID = "selfcheck-openrouter-meta"
            let routerJSON = #"{"data":[{"id":"or-mandatory","reasoning":{"mandatory":true,"supported_efforts":["max","high","low"]}},{"id":"or-minimal","reasoning":{"supported_efforts":["minimal","high"]}},{"id":"or-bare-mandatory","mandatory":true}]}"#.data(using: .utf8)!
            let routerIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
                from: routerJSON,
                providerID: routerID
            )
            try expect(
                routerIDs == ["or-bare-mandatory", "or-mandatory", "or-minimal"],
                "OpenRouter 模型列表解析错误：\(routerIDs)"
            )
            try expect(
                ModelThinkingCache.shared.hasCachedSpecs(providerID: routerID),
                "批量写入后应命中 provider 缓存"
            )
            try expect(
                !ModelThinkingCache.shared.hasCachedSpecs(providerID: "missing-\(UUID().uuidString)"),
                "未缓存 provider 不应误报"
            )

            let mandatory = ModelThinkingCache.shared.spec(providerID: routerID, model: "or-mandatory")
            try expect(
                mandatory?.supportsReasoning == true
                    && mandatory?.levels == [.low, .high, .max]
                    && mandatory?.canDisable == false,
                "OpenRouter reasoning 对象解析错误"
            )
            let minimal = ModelThinkingCache.shared.spec(providerID: routerID, model: "or-minimal")
            try expect(
                minimal?.supportsReasoning == true
                    && minimal?.levels == [.minimal, .high]
                    && minimal?.canDisable == nil,
                "OpenRouter minimal 档位解析错误"
            )
            let bare = ModelThinkingCache.shared.spec(providerID: routerID, model: "or-bare-mandatory")
            try expect(
                bare?.supportsReasoning == true
                    && bare?.levels == nil
                    && bare?.canDisable == false,
                "OpenRouter 顶层 mandatory 解析错误"
            )
            let bareProvider = ProviderSetting(
                id: routerID, kind: .openRouter, model: "or-bare-mandatory", thinkingLevel: .off
            )
            try expect(
                bareProvider.thinkingCapability.selectableLevels == ThinkingLevel.fullOnLadder,
                "强制思考且无档位时应保留可用 on-level，而非死单档"
            )

            let anthropicID = "selfcheck-anthropic-meta"
            let anthropicJSON = #"{"data":[{"id":"claude-opus-5-5","capabilities":{"thinking":{"supported":true,"types":{"disabled":{"supported":false}}},"effort":{"low":{"supported":true},"high":{"supported":true},"xhigh":{"supported":false}}}}]}"#.data(using: .utf8)!
            let anthropicIDs = try RemoteModelMetadataExtractor.parseOpenAIStyleModels(
                from: anthropicJSON,
                providerID: anthropicID
            )
            try expect(anthropicIDs == ["claude-opus-5-5"], "Anthropic capabilities 列表解析错误")
            let claudeSpec = ModelThinkingCache.shared.spec(providerID: anthropicID, model: "claude-opus-5-5")
            try expect(
                claudeSpec?.supportsReasoning == true
                    && claudeSpec?.levels == [.low, .high]
                    && claudeSpec?.canDisable == false,
                "Anthropic capabilities 解析错误"
            )
            let claudeProvider = ProviderSetting(
                id: anthropicID, kind: .anthropic, model: "claude-opus-5-5", thinkingLevel: .off
            )
            try expect(
                claudeProvider.thinkingCapability.selectableLevels == [.low, .high],
                "上游 Anthropic 能力未覆盖本地回退"
            )
            return "OpenRouter mandatory/minimal / Anthropic capabilities / 批量缓存 ok"
        }

        // 活跃 Dec 2026 模型回退与 4xx 判定
        check("llm.activeModelFallback") {
            let carbon = ProviderSetting(kind: .gemini, model: "gemini-4-carbon", thinkingLevel: .off)
            try expect(
                carbon.thinkingCapability.selectableLevels == [.low, .medium, .high],
                "Gemini 4 Carbon 档位错误"
            )
            try expect(
                carbon.thinkingCapability.normalize(.off) == .low
                    && carbon.thinkingCapability.normalize(.xhigh) == .high,
                "Gemini 4 Carbon 档位钳制错误"
            )
            let neon = ProviderSetting(kind: .gemini, model: "gemini-4-neon", thinkingLevel: .off)
            let helium = ProviderSetting(kind: .gemini, model: "gemini-helium", thinkingLevel: .off)
            try expect(
                neon.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh]
                    && helium.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh],
                "Gemini 4 Neon / Helium 档位错误"
            )

            let forcedTool = LLMRequest(
                model: "gemini-4-carbon",
                messages: [.user("hi")],
                stream: false,
                tools: [LLMToolDefinition(name: "read", description: "d", parametersJSON: #"{"type":"object"}"#)],
                toolChoiceName: "read"
            )
            let geminiData = GeminiClient.requestBody(for: forcedTool, provider: carbon)
            let geminiRaw = String(data: geminiData, encoding: .utf8) ?? ""
            let geminiBody = try JSONSerialization.jsonObject(with: geminiData) as? [String: Any] ?? [:]
            let genConfig = geminiBody["generationConfig"] as? [String: Any]
            try expect(
                (genConfig?["thinkingConfig"] as? [String: Any])?["thinkingLevel"] == nil
                    && !geminiRaw.contains("MINIMAL"),
                "Gemini 4 强制工具调用不应发送 MINIMAL"
            )

            let astraResponses = ProviderSetting(kind: .openAICompatible, model: "gpt-6.3-astra", preset: .openAI, wireProtocol: .responses)
            let astraChat = ProviderSetting(kind: .openAICompatible, model: "openai/gpt-6.3-astra", preset: .openAI, wireProtocol: .chatCompletions)
            let sol = ProviderSetting(kind: .openAICompatible, model: "gpt-6.2-sol", preset: .openAI, wireProtocol: .responses)
            let luna = ProviderSetting(kind: .openAICompatible, model: "gpt-6-luna", preset: .custom, wireProtocol: .chatCompletions)
            try expect(
                astraResponses.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh, .max],
                "GPT-6 Astra Responses 档位错误"
            )
            try expect(
                astraChat.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh]
                    && sol.thinkingCapability.selectableLevels == [.low, .medium, .high, .xhigh],
                "GPT-6 Astra/Sol Chat 档位错误"
            )
            try expect(
                luna.thinkingCapability.selectableLevels == [.off, .low, .medium, .high, .xhigh],
                "GPT-6 Luna 档位错误"
            )

            let go = ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)
            try expect(
                go.resolvedModel == "deepseek-v4.1-flash"
                    && go.thinkingCapability.selectableLevels == [.off, .low, .high, .max],
                "OpenCode Go 默认 DeepSeek 档位错误"
            )
            for wire in OpenAIWireProtocol.allCases {
                let gateway = ProviderSetting(kind: .openAICompatible, model: "deepseek-v4.1-flash", preset: .custom, wireProtocol: wire)
                try expect(
                    gateway.thinkingCapability.selectableLevels == [.off, .low, .high, .max],
                    "多模型网关 DeepSeek 档位错误：\(wire.rawValue)"
                )
            }

            let deepSeekAnthropic = ProviderSetting(kind: .deepseek, model: "deepseek-v4.1-flash", wireProtocol: .anthropicMessages)
            try expect(
                deepSeekAnthropic.thinkingCapability.wireFormat == .anthropicAdaptive
                    && deepSeekAnthropic.thinkingCapability.selectableLevels == [.off, .low, .high, .max],
                "DeepSeek Anthropic 模式线路错误"
            )

            let routerOff = ProviderSetting(kind: .openRouter, model: "openrouter-model", thinkingLevel: .off)
            try expect(
                routerOff.thinkingCapability.selectableLevels == [.off] + ThinkingLevel.fullOnLadder,
                "OpenRouter 未知模型应保留完整 7 级阶梯"
            )
            let routerOffRequest = LLMRequest(model: "openrouter-model", messages: [.user("hi")], stream: false)
            let routerOffData = routerOffRequest.jsonBody(provider: routerOff)
            let routerOffBody = try JSONSerialization.jsonObject(with: routerOffData) as? [String: Any] ?? [:]
            let routerReasoning = routerOffBody["reasoning"] as? [String: Any]
            try expect(
                routerReasoning?["enabled"] as? Bool == false
                    && routerReasoning?["effort"] == nil,
                "OpenRouter 关闭思考应发送 reasoning.enabled=false"
            )

            try expect(
                OpenAICompatibleClient.isUnsupportedReasoning(
                    status: 400,
                    body: "Unsupported parameter: reasoning_effort"
                ),
                "OpenAI 兼容应识别不支持的 reasoning 字段"
            )
            try expect(
                OpenAICompatibleClient.isUnsupportedReasoning(
                    status: 422,
                    body: "unknown field enable_thinking"
                ),
                "OpenAI 兼容应识别 unknown enable_thinking"
            )
            try expect(
                OpenAICompatibleClient.isUnsupportedReasoning(status: 400, body: "reasoning is mandatory")
                    && OpenAICompatibleClient.isUnsupportedReasoning(status: 400, body: "推理不可关闭")
                    && !OpenAICompatibleClient.isUnsupportedReasoning(
                        status: 500,
                        body: "reasoning is mandatory"
                    )
                    && !OpenAICompatibleClient.isUnsupportedReasoning(
                        status: 400,
                        body: "invalid model"
                    ),
                "OpenAI 兼容 mandatory/4xx 判定错误"
            )
            try expect(
                AnthropicClient.isUnsupportedThinking(status: 400, body: "output_config is invalid")
                    && AnthropicClient.isUnsupportedThinking(status: 400, body: "thinking.type not supported")
                    && !AnthropicClient.isUnsupportedThinking(status: 401, body: "thinking")
                    && !AnthropicClient.isUnsupportedThinking(status: 400, body: "invalid model"),
                "Anthropic thinking 4xx 判定错误"
            )
            return "Gemini 4 / GPT-6 / DeepSeek / OpenRouter / 4xx helpers ok"
        }

        // 服务商线路配置：预设端点、协议切换、会话头与模型列表根地址
        check("provider.wireConfig") {
            let go = ProviderSetting(kind: .openAICompatible, preset: .openCodeGo)
            try expect(go.baseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go Chat 根地址错误：\(go.baseURL)")
            try expect(go.requestStyle.sessionHeader == "x-opencode-session",
                       "OpenCode Go 应发送会话头")
            try expect(go.requestStyle.sendsStreamOptions == false,
                       "OpenCode Go 不应发送 stream_options")
            try expect(go.resolvedModel == "deepseek-v4.1-flash",
                       "OpenCode Go 默认模型错误")
            try expect(go.wireBaseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go Chat 请求地址错误")
            try expect(go.modelsBaseURL == "https://opencode.ai/inference/go/openai/v1",
                       "OpenCode Go 模型列表地址错误")

            var messagesGo = go
            messagesGo.applyWireProtocol(.anthropicMessages)
            try expect(messagesGo.baseURL == "https://opencode.ai/inference/go/anthropic/v1",
                       "切换 Messages 后地址未迁移：\(messagesGo.baseURL)")
            try expect(messagesGo.wireBaseURL == "https://opencode.ai/inference/go/anthropic/v1",
                       "Messages 请求地址错误：\(messagesGo.wireBaseURL)")

            let kimi = ProviderSetting(kind: .openAICompatible, preset: .kimi)
            var kimiMessages = kimi
            kimiMessages.applyWireProtocol(.anthropicMessages)
            try expect(kimiMessages.modelsBaseURL == "https://api.moonshot.cn/v1",
                       "Kimi Messages 的模型列表应回到 Chat 根地址：\(kimiMessages.modelsBaseURL)")

            let proxy = ProviderSetting(
                kind: .openAICompatible,
                baseURL: "https://proxy.example.com/v1",
                model: "m",
                preset: .openCodeGo
            )
            try expect(proxy.wireBaseURL == "https://proxy.example.com/v1",
                       "自定义代理地址不应被预设覆盖：\(proxy.wireBaseURL)")
            try expect(proxy.requestStyle.sessionHeader != nil,
                       "绑定 Go 预设时仍应发送会话头")

            try expect(OpenAICompatiblePreset.commandCode.defaultBaseURL == "https://api.commandcode.ai/provider/v1",
                       "Command Code 地址错误")
            try expect(OpenAICompatiblePreset.openDesign.defaultBaseURL == "https://amr-link.open-design.ai/v1",
                       "OpenDesign 地址错误")

            let miniMax = ProviderSetting(kind: .openAICompatible, preset: .miniMax)
            let openDesign = ProviderSetting(kind: .openAICompatible, preset: .openDesign)
            try expect(miniMax.requestStyle.messagesAuth == .bearer,
                       "MiniMax Messages 应使用 Bearer")
            try expect(openDesign.requestStyle.messagesAuth == .bearer,
                       "OpenDesign Messages 应使用 Bearer")
            try expect(go.requestStyle.messagesAuth == .xApiKey,
                       "OpenCode Go Messages 应使用 x-api-key")
            try expect(ProviderSetting(kind: .anthropic).requestStyle.messagesAuth == .xApiKey,
                       "Anthropic Messages 应使用 x-api-key")
            return "preset endpoints / protocol switch / session header ok"
        }

        // Anthropic /v1/messages 请求体与供应方品牌识别
        check("llm.anthropicAndBranding") {
            let leadingAssistant = LLMRequest(
                model: "claude-opus-5-5",
                messages: [.system("sys"), .assistant("prev"), .user("u1"), .user("u2")],
                stream: false,
                temperature: 0.7,
                maxTokens: 4096
            )
            let anthropicHigh = ProviderSetting(kind: .anthropic, model: "claude-opus-5-5", thinkingLevel: .high)
            let data = AnthropicClient.requestBody(for: leadingAssistant, provider: anthropicHigh)
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            try expect(obj["system"] as? String == "sys", "Anthropic 应把 system 拆到顶层字段")
            let msgs = obj["messages"] as? [[String: Any]] ?? []
            try expect(msgs.first?["role"] as? String == "user", "Anthropic 首条非 system 消息必须为 user")
            try expect(msgs.count == 3, "连续两条 user 应合并为一条")
            try expect((obj["thinking"] as? [String: Any])?["type"] as? String == "adaptive",
                       "Anthropic 开启思考应发 thinking.adaptive")
            try expect((obj["output_config"] as? [String: Any])?["effort"] as? String == "high",
                       "Anthropic 开启思考应发顶层 output_config.effort")
            try expect(obj["temperature"] == nil,
                       "Anthropic 2026-10-21 协议不再发送 temperature")

            let toolReq = LLMRequest(
                model: "claude-opus-5-5",
                messages: [.user("extract")],
                stream: false,
                maxTokens: 4096,
                tools: [LLMToolDefinition(name: "create_character_card", description: "d", parametersJSON: #"{"type":"object"}"#)],
                toolChoiceName: "create_character_card",
                parallelToolCalls: false
            )
            let anthropicMax = ProviderSetting(kind: .anthropic, model: "claude-opus-5-5", thinkingLevel: .max)
            let toolData = AnthropicClient.requestBody(for: toolReq, provider: anthropicMax)
            let toolObj = try JSONSerialization.jsonObject(with: toolData) as? [String: Any] ?? [:]
            try expect(toolObj["thinking"] == nil, "强制 tool_choice 时不应发 thinking")
            try expect((toolObj["tool_choice"] as? [String: Any])?["name"] as? String == "create_character_card",
                       "Anthropic tool_choice 应指定工具名")

            // 品牌识别（OpenAI 兼容不包含 DeepSeek / OpenRouter / Claude，未知 host 回落 ProviderOpenAI）
            try expect(ProviderKind.anthropic.logoAssetName(forBaseURL: nil) == "ProviderAnthropic",
                       "Claude 应使用 ProviderAnthropic")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://api.kimi.com/coding/v1") == "ProviderKimi",
                       "Kimi Coding Plan 应识别为 ProviderKimi")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://open.bigmodel.cn/api/coding/paas/v4") == "ProviderZai",
                       "GLM Coding Plan 应识别为 ProviderZai")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://api.deepseek.com") == "ProviderOpenAI",
                       "OpenAI 兼容不应再匹配 DeepSeek")
            try expect(ProviderKind.openAICompatible.logoAssetName(forBaseURL: "https://proxy.example.com/openai/v1") == "ProviderOpenAI",
                       "未知 host 不应受路径 /openai/ 干扰，应回落 ProviderOpenAI")
            try expect(ModelCatalog.latest(for: .anthropic) == "claude-opus-5-5",
                       "Anthropic 默认模型应为最新 claude-opus-5-5")
            try expect(TokenEstimator.contextWindow(for: "claude-opus-5-5") == 1_000_000,
                       "Claude 5.5 上下文窗口应为 1M")

            return "anthropic request + brand rules ok"
        }

        // 200 流里的 error 块不能被静默丢弃
        check("llm.streamError") {
            let errorJSON = #"{"error":{"message":"rate limit exceeded","type":"rate_limit"}}"#
            try expect(
                OpenAICompatibleClient.streamErrorDetail(from: Data(errorJSON.utf8))
                    == "rate_limit：rate limit exceeded",
                "SSE 错误块没有解出详情"
            )
            let normalJSON = #"{"choices":[{"delta":{"content":"hi"}}]}"#
            try expect(
                OpenAICompatibleClient.streamErrorDetail(from: Data(normalJSON.utf8)) == nil,
                "正常 chunk 不应被当成错误"
            )
            try expect(
                LLMError.streamError(detail: "x").localizedDescription == "生成中断：x",
                "streamError 文案不对"
            )
            return "SSE 错误块识别 ok"
        }

        // 书稿落盘加密：密文、读回、拒绝旧明文、篡改拒绝
        check("store.encryption") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("enc-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let projectID = "enc-fixture"
            var payload = ProjectPayload()
            payload.manuscript = "ENCRYPTION_MARKER 正文"
            try files.savePayload(payload, projectID: projectID)

            let url = files.projectDirectory(projectID)
                .appendingPathComponent("payload.json")
            let sealed = try Data(contentsOf: url)
            try expect(PayloadCipher.isEncrypted(sealed), "payload.json 应带加密魔数")
            try expect(sealed.range(of: Data("ENCRYPTION_MARKER".utf8)) == nil,
                       "密文里不应出现正文标记")
            try expect(files.loadPayload(projectID).manuscript == payload.manuscript,
                       "解密读回不一致")

            // 未加密文件不再自动迁移：应判定为损坏，且不改写原文件。
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let plainPayload = try encoder.encode(payload)
            try plainPayload.write(to: url, options: .atomic)
            if case .corrupted = files.loadPayloadState(projectID) {
                // 预期：无魔数的明文按损坏处理
            } else {
                throw Failure(message: "旧明文 payload 应被判定为损坏")
            }
            try expect(try Data(contentsOf: url) == plainPayload, "读取失败不应改写明文文件")
            try sealed.write(to: url, options: .atomic)

            // 认证标签被篡改后必须解密失败，禁止静默返回错误数据。
            var tampered = sealed
            tampered[tampered.count - 1] ^= 0xFF
            var rejected = false
            do { _ = try PayloadCipher.open(tampered) } catch { rejected = true }
            try expect(rejected, "被篡改的密文不应解密成功")

            // 正文独立文件：优先于 payload.json 里的旧 manuscript。
            try files.saveBody(
                "BODY_MARKER 正文",
                chapters: [Chapter(title: "第一章", location: 0)],
                projectID: projectID
            )
            let pagesURL = files.projectDirectory(projectID)
                .appendingPathComponent("body.pages", isDirectory: true)
            let pageURL = pagesURL.appendingPathComponent("0000.bin")
            let metaURL = files.projectDirectory(projectID)
                .appendingPathComponent("body.meta.json")
            let sealedPage = try Data(contentsOf: pageURL)
            try expect(PayloadCipher.isEncrypted(sealedPage), "正文页应带加密魔数")
            try expect(
                sealedPage.range(of: Data("BODY_MARKER".utf8)) == nil,
                "正文页密文里不应出现正文标记"
            )
            let sealedMeta = try Data(contentsOf: metaURL)
            try expect(PayloadCipher.isEncrypted(sealedMeta), "body.meta.json 应加密")
            try expect(files.loadBodyMeta(projectID)?.pageCount == 1, "页数元数据不对")
            try expect(
                files.loadBodyPage(projectID, index: 0) == "BODY_MARKER 正文",
                "单页解密不一致"
            )
            let bodyLoaded = files.loadFullPayload(projectID)
            try expect(bodyLoaded.manuscript == "BODY_MARKER 正文", "正文文件读回不一致")
            try expect(bodyLoaded.chapters.first?.title == "第一章", "章节索引读回不一致")

            // 缺正文文件时按正文缺失处理，不再从 payload.json 回退旧正文。
            try FileManager.default.removeItem(at: pagesURL)
            try FileManager.default.removeItem(at: metaURL)
            if case .missing = files.loadBodyResult(projectID) {
                // 预期：正文元数据与页文件均缺失
            } else {
                throw Failure(message: "缺正文页时应报告 missing")
            }

            return "落盘密文 / 读回 / 拒绝旧明文 / 篡改拒绝 / 正文独立文件 均通过"
        }

        // 损坏的 payload 禁止作为空书稿处理：以只读模式打开，且阻止任何写盘操作
        check("store.corruptPayload") {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("corrupt-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: root) }
            let files = FileStore(root: root)
            let project = Project(id: "corrupt-book", title: "损坏测试")
            try files.saveProject(project)
            let payloadURL = files.projectDirectory(project.id)
                .appendingPathComponent("payload.json")
            try Data("这不是 JSON".utf8).write(to: payloadURL, options: .atomic)

            let store = AppStore(fileStore: files)
            let session = store.openSession(for: project)
            try expect(session.isReadOnly, "损坏 payload 应按只读打开")
            try expect(
                store.errorMessage?.contains("只读") == true,
                "应上屏只读原因：\(store.errorMessage ?? "nil")"
            )

            let before = try Data(contentsOf: payloadURL)
            session.payload.composerDraft = "不应落盘"
            session.saveNow()
            let after = try Data(contentsOf: payloadURL)
            try expect(before == after, "只读会话不应覆盖 payload.json")
            return "损坏 payload 只读保护 ok"
        }

        // SHA-256 摘要辅助
        check("summary.metadata") {
            try expect(
                ContentHash.of("hello")
                    == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                "SHA-256 十六进制摘要不对：\(ContentHash.of("hello"))"
            )
            return "SHA-256 摘要通过"
        }

        // 生成中断恢复：进程在生成过程中被终止后，下次启动需将消息标记为中断状态。
        check("generation.recovery") {
            var payload = ProjectPayload()
            payload.generatingMessageID = "msg-1"
            try expect(
                payload.recoverInterruptedGeneration() == "msg-1",
                "未恢复生成中的消息"
            )
            try expect(payload.generatingMessageID == nil, "generatingMessageID 未清空")
            try expect(
                payload.interruptedMessageIDs == ["msg-1"],
                "中断标记未写入"
            )
            try expect(
                payload.recoverInterruptedGeneration() == nil,
                "没有生成任务时不应重复标记"
            )
            return "生成中断恢复通过"
        }

        // 大正文 JSON 编解码耗时（只记录，不做硬门槛）
        check("perf.manuscriptCodec") {
            let body = String(repeating: "字", count: 200_000)
            let payload = ProjectPayload(manuscript: body)
            let started = Date()
            let data = try Archive.jsonEncoder.encode(payload)
            let decoded = try Archive.jsonDecoder.decode(
                ProjectPayload.self,
                from: data
            )
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            try expect(decoded.manuscript.count == body.count,
                       "编解码后正文长度不一致")
            return "20 万字 payload 编解码 \(milliseconds)ms，\(data.count / 1024)KB"
        }

        // 章节扫描耗时（正文是拼出来的，避免测到 I/O）
        check("perf.chapterScan") {
            var parts: [String] = []
            parts.reserveCapacity(2_000)
            for index in 0..<2_000 {
                parts.append("第\(index)章 测试\n这是一段正文。\n")
            }
            let body = parts.joined()
            let started = Date()
            let chapters = ChapterScanner.scan(body)
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            try expect(chapters.count == 2_000,
                       "章节数不对：应 2000，实际 \(chapters.count)")
            return "\(body.count) 字扫出 \(chapters.count) 章，\(milliseconds)ms"
        }

        // 宇宙条目：全局启用与本书勾选，缺一不可
        check("universe.enabledGate") {
            var settings = AppSettings()
            settings.universeEntries = [
                UniverseEntry(id: "on", title: "启用"),
                UniverseEntry(id: "off", title: "停用", enabled: false),
            ]
            let injected = settings.enabledUniverseEntries(for: ["on", "off", "missing"])
            try expect(
                injected.map(\.id) == ["on"],
                "只应注入全局启用且本书勾选的条目，实际 \(injected.map(\.id))"
            )
            try expect(
                settings.enabledUniverseEntries(for: []).isEmpty,
                "本书未勾选时不应注入"
            )
            let entry = UniverseEntry(
                id: "x",
                title: "宇宙条目",
                body: "正文",
                kind: .worldbook,
                enabled: false,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            let decoded = try Archive.jsonDecoder.decode(
                UniverseEntry.self,
                from: try Archive.jsonEncoder.encode(entry)
            )
            try expect(decoded == entry, "UniverseEntry 应支持 Codable 往返")
            return "宇宙全局启用 / 本书勾选 ok"
        }

    }
}
#endif
