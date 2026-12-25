import Foundation

/// 发送给 LLM 的消息结构。与 `ChatMessage` 区分：`ChatMessage` 为 UI 层
/// 编辑实体（包含多分支），此处仅包含实际发送所需的 role 与 content。
struct LLMMessage: Codable, Hashable {
    var role: String
    var content: String
    var reasoningContent: String? = nil
    /// 模型发起的函数调用清单（工具对话轮次序列化用）。
    var toolCalls: [LLMToolCall]? = nil
    /// 工具返回消息关联的调用 ID（`role == "tool"` 时附带）。
    var toolCallID: String? = nil

    static func system(_ s: String) -> LLMMessage { .init(role: "system", content: s) }
    static func user(_ s: String) -> LLMMessage { .init(role: "user", content: s) }
    static func assistant(
        _ s: String,
        reasoningContent: String? = nil
    ) -> LLMMessage {
        .init(role: "assistant", content: s, reasoningContent: reasoningContent)
    }
    static func assistantToolCalls(
        _ calls: [LLMToolCall],
        content: String = "",
        reasoningContent: String? = nil
    ) -> LLMMessage {
        .init(
            role: "assistant",
            content: content,
            reasoningContent: reasoningContent,
            toolCalls: calls.isEmpty ? nil : calls
        )
    }
    static func toolResult(callID: String, content: String) -> LLMMessage {
        .init(role: "tool", content: content, toolCallID: callID)
    }
}

/// 发给 `tools` 的函数定义（OpenAI function calling）。
struct LLMToolDefinition: Sendable, Hashable {
    var name: String
    var description: String
    var parametersJSON: String
}

/// 模型返回的函数调用（各协议解析后统一为此结构）。
struct LLMToolCall: Codable, Hashable, Sendable {
    var id: String
    var functionName: String
    var arguments: String
}

/// 推理方言：统一封装不同服务商/模型对 `reasoning_content` 字段的差异。
enum ReasoningDialect {
    case deepseek
    case kimi
    case glm
    case standard

    init(isDeepSeek: Bool, model: String) {
        if isDeepSeek {
            self = .deepseek
            return
        }
        let lower = model.lowercased()
        if lower.contains("deepseek") {
            self = .deepseek
        } else if lower.contains("kimi") || lower.contains("moonshot") {
            self = .kimi
        } else if lower.contains("glm") {
            self = .glm
        } else {
            self = .standard
        }
    }

    var supportsReasoningContent: Bool { self != .standard }
}

/// 一次聊天补全请求。
///
/// 请求体包含基础模型、消息与采样字段；思考档位非关闭时按服务商协议追加推理参数。
struct LLMRequest {
    var model: String
    var messages: [LLMMessage]
    var stream: Bool
    var temperature: Double
    var maxTokens: Int
    /// 思考意图（默认跟随服务商配置）。
    var thinkingIntent: ThinkingIntent
    /// 是否发送 `stream_options: {include_usage: true}`。
    var sendStreamOptions: Bool
    /// 幂等键，进 `Idempotency-Key` 头。非空才发。
    var attemptId: String?
    /// 输出因 `finish_reason=length` 被截断时是否直接报错。
    /// 结构化 JSON 任务要求完整输出，截断内容禁止作为有效结果解析。
    var failOnLength: Bool
    /// 工具定义；非空时序列化 `tools`。
    var tools: [LLMToolDefinition]?
    /// 强制指定函数调用名；非空时序列化 `tool_choice`。
    var toolChoiceName: String?
    /// 是否允许并行工具调用；非 nil 时序列化 `parallel_tool_calls`。
    var parallelToolCalls: Bool?
    /// 本次请求不发送任何 `thinking`/`reasoning` 字段（用于 400 后剥离不支持参数的降级重试）。
    var omitThinking: Bool
    /// 400 重试时无条件附带 `"thinking": {"type": "disabled"}`。
    var forceThinkingDisabledLiteral: Bool
    /// Responses API 顶层 `instructions` 承载的本轮尾部预设锚定，不进入 `input` 消息流。
    var ephemeralTailInstruction: String?
    /// Responses API 稳定路由缓存键，随书稿冻结前缀保持稳定。
    var promptCacheKey: String?
    /// Anthropic 稳定断点是否请求 1 小时缓存 TTL。
    var extendedCacheTTL: Bool

    init(
        model: String,
        messages: [LLMMessage],
        stream: Bool = true,
        temperature: Double = 0.2,
        maxTokens: Int = 4096,
        thinkingIntent: ThinkingIntent = .inherit,
        sendStreamOptions: Bool = true,
        attemptId: String? = nil,
        failOnLength: Bool = false,
        tools: [LLMToolDefinition]? = nil,
        toolChoiceName: String? = nil,
        parallelToolCalls: Bool? = nil,
        omitThinking: Bool = false,
        forceThinkingDisabledLiteral: Bool = false,
        ephemeralTailInstruction: String? = nil,
        promptCacheKey: String? = nil,
        extendedCacheTTL: Bool = false
    ) {
        self.model = model
        self.messages = messages
        self.stream = stream
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.thinkingIntent = thinkingIntent
        self.sendStreamOptions = sendStreamOptions
        self.attemptId = attemptId
        self.failOnLength = failOnLength
        self.tools = tools
        self.toolChoiceName = toolChoiceName
        self.parallelToolCalls = parallelToolCalls
        self.omitThinking = omitThinking
        self.forceThinkingDisabledLiteral = forceThinkingDisabledLiteral
        self.ephemeralTailInstruction = ephemeralTailInstruction
        self.promptCacheKey = promptCacheKey
        self.extendedCacheTTL = extendedCacheTTL
    }

    var hasForcedToolChoice: Bool {
        !(tools?.isEmpty ?? true)
            && !(toolChoiceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func resolveThinking(for provider: ProviderSetting) -> ResolvedThinking {
        ThinkingResolver.resolve(
            intent: thinkingIntent,
            provider: provider,
            model: model,
            forcesTool: hasForcedToolChoice,
            omitThinking: omitThinking,
            forceThinkingDisabledLiteral: forceThinkingDisabledLiteral
        )
    }

    /// 序列化请求体；思考档位与推理字段按服务商能力档案决定。
    func jsonBody(provider: ProviderSetting) -> Data {
        let style = provider.requestStyle
        let resolved = resolveThinking(for: provider)
        let dialect = ReasoningDialect(isDeepSeek: style.isDeepSeek, model: model)
        let serializedMessages = messages.map { serializeMessage($0, dialect: dialect) }

        var body: [String: Any] = [
            "model": model,
            "messages": serializedMessages,
            "stream": stream,
        ]
        if stream, sendStreamOptions, style.sendsStreamOptions {
            body["stream_options"] = ["include_usage": true]
        }

        applyThinkingConfig(
            to: &body,
            resolved: resolved
        )

        let mappedTools: [[String: Any]] = (tools ?? []).compactMap { tool in
            guard let data = tool.parametersJSON.data(using: .utf8),
                  let params = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }
            return [
                "type": "function",
                "function": [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": params,
                ] as [String: Any],
            ]
        }
        if !mappedTools.isEmpty {
            body["tools"] = mappedTools
            if let toolChoiceName, !toolChoiceName.isEmpty {
                body["tool_choice"] = [
                    "type": "function",
                    "function": ["name": toolChoiceName],
                ] as [String: Any]
            }
            if let parallelToolCalls {
                body["parallel_tool_calls"] = parallelToolCalls
            }
        }

        body["max_tokens"] = maxTokens

        // 固定键序序列化，避免嵌套字典 hash 抖动破坏服务端 KV Cache 前缀匹配。
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    private func serializeMessage(_ msg: LLMMessage, dialect: ReasoningDialect) -> [String: Any] {
        var dict: [String: Any] = ["role": msg.role, "content": msg.content]
        if msg.role == "tool", let callID = msg.toolCallID, !callID.isEmpty {
            dict["tool_call_id"] = callID
            return dict
        }
        guard msg.role == "assistant" else { return dict }
        if dialect.supportsReasoningContent,
           let reasoning = msg.reasoningContent,
           !reasoning.isEmpty {
            dict["reasoning_content"] = reasoning
        }
        if let calls = msg.toolCalls, !calls.isEmpty {
            dict["tool_calls"] = calls.map { call in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.functionName,
                        "arguments": call.arguments,
                    ],
                ] as [String: Any]
            }
        }
        return dict
    }

    private func applyThinkingConfig(
        to body: inout [String: Any],
        resolved: ResolvedThinking
    ) {
        if resolved.forceThinkingDisabledLiteral {
            body["thinking"] = ["type": "disabled"]
            body["temperature"] = temperature
            return
        }
        if resolved.omitThinking {
            body["temperature"] = temperature
            return
        }

        if resolved.shouldSendTemperature {
            body["temperature"] = temperature
        }

        let effort = resolved.wireEffort
        switch resolved.wireFormat {
        case .none:
            break
        case .openAIChatEffort(let emitNoneWhenOff):
            if resolved.isEnabled || emitNoneWhenOff {
                body["reasoning_effort"] = effort
            }
        case .openRouterReasoning:
            if resolved.isEnabled {
                body["reasoning"] = ["effort": effort]
            } else {
                body["reasoning"] = ["enabled": false]
            }
        case .deepSeekChat:
            if resolved.isEnabled {
                body["thinking"] = ["type": "enabled"]
                body["reasoning_effort"] = effort
            } else {
                body["thinking"] = ["type": "disabled"]
            }
        case .glmChat:
            body["thinking"] = ["type": "enabled"]
            body["reasoning_effort"] = effort
        case .kimiChat:
            body["reasoning_effort"] = effort
        case .qwenChat:
            if resolved.isEnabled {
                body["enable_thinking"] = true
                body["reasoning_effort"] = effort
            } else {
                body["enable_thinking"] = false
            }
        case .hunyuanChat:
            body["reasoning_effort"] = resolved.isEnabled ? effort : "no_think"
        case .openAIResponses, .anthropicAdaptive, .anthropicEffortOnly,
             .anthropicEnabledToggle, .geminiThinkingConfig:
            break
        }
    }
}

/// 流式事件枚举。除正文增量外，支持携带「思考过程」「只读工具调用」与「结束原因」：
/// DeepSeek 等推理模型会优先输出 `reasoning_content`。
enum LLMStreamEvent: Equatable {
    case delta(String)
    case reasoning(String)
    case toolCalls([LLMToolCall])
    case finished(reason: String?)
}

enum LLMError: LocalizedError, Equatable {
    case notConfigured
    case missingAPIKey(String)
    case badURL(String)
    case http(status: Int, body: String)
    case decoding(String)
    case cancelled
    /// 空响应错误。附带服务端原始响应内容，便于明确具体错误原因。
    case emptyResponse(detail: String)
    /// 命中输出上限，响应被截断。结构化 JSON 任务不能继续解析。
    case truncated(detail: String)
    /// 服务端在 200 响应里下发的错误，或流在结束标记前中断。
    case streamError(detail: String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "暂无可用的 AI 服务商，请先在设置中填写服务地址与 API Key。"
        case .missingAPIKey(let name):
            return "尚未填写 \(name) 的 API Key。"
        case .badURL(let url):
            return "服务地址不合法：\(url)"
        case .http(let status, let body):
            let snippet = body.prefix(300)
            return "请求失败（HTTP \(status)）：\(snippet)"
        case .decoding(let detail):
            return "响应解析失败：\(detail)"
        case .cancelled:
            return "已取消。"
        case .emptyResponse(let detail):
            if detail.isEmpty {
                return "模型返回了空响应，请检查模型兼容性或切换流式模式。"
            }
            return "模型返回了空响应。服务端原始返回：\(detail)"
        case .truncated(let detail):
            return "模型输出触及上限，响应被截断；本段未应用。\(detail)"
        case .streamError(let detail):
            return "生成中断：\(detail)"
        }
    }
}

extension Error {
    /// 取消操作包含三种形态：结构化并发取消、URLSession 错误及客户端统一映射后的 `LLMError`。
    /// 生成流程依赖此判定区分「用户主动停止」与「请求实际失败」。
    var isLLMCancellation: Bool {
        if self is CancellationError { return true }
        if let llm = self as? LLMError { return llm == .cancelled }
        if let url = self as? URLError { return url.code == .cancelled }
        return false
    }
}

/// 单次 LLM 请求的结构化 Token 用量记录（含缓存命中量），替代全局可变统计读取。
struct LLMUsageRecord: Sendable, Equatable {
    let promptTokens: Int
    let completionTokens: Int
    let cachedTokens: Int
    var totalTokens: Int { promptTokens + completionTokens }
}

/// 单次 LLM 请求的 Token 用量统计与本地估算回退。
enum LLMTokenUsage {
    struct CacheStats: Sendable, Equatable {
        var requestsWithUsage: Int = 0
        var totalPromptTokens: Int = 0
        var totalCachedPromptTokens: Int = 0
        var lastProvider: String = ""
        var lastPromptTokens: Int = 0
        var lastCachedTokens: Int = 0

        var hitRate: Double {
            totalPromptTokens > 0 ? Double(totalCachedPromptTokens) / Double(totalPromptTokens) : 0
        }
    }

    private final class CacheStatsBox: @unchecked Sendable {
        let lock = NSLock()
        var stats = CacheStats()
    }

    private static let cacheBox = CacheStatsBox()

    static func recordCacheObservation(
        provider: String,
        promptTokens: Int,
        cachedTokens: Int
    ) {
        guard promptTokens > 0 || cachedTokens > 0 else { return }
        let safePrompt = max(0, promptTokens)
        let safeCached = safePrompt > 0 ? min(safePrompt, max(0, cachedTokens)) : max(0, cachedTokens)
        cacheBox.lock.lock()
        cacheBox.stats.requestsWithUsage += 1
        cacheBox.stats.totalPromptTokens += safePrompt
        cacheBox.stats.totalCachedPromptTokens += safeCached
        cacheBox.stats.lastProvider = provider
        cacheBox.stats.lastPromptTokens = safePrompt
        cacheBox.stats.lastCachedTokens = safeCached
        cacheBox.lock.unlock()
    }

    static func currentCacheStats() -> CacheStats {
        cacheBox.lock.lock()
        defer { cacheBox.lock.unlock() }
        return cacheBox.stats
    }
    /// 优先采用服务端返回的 `usage` 拆分量；若仅返回一侧或未返回（如部分流式网关或中途停止），
    /// 则在已产生有效输出时按 `TokenEstimator` 补齐缺失侧，返回结构化 `LLMUsageRecord`。
    static func resolveRecord(
        reportedPrompt: Int? = nil,
        reportedCompletion: Int? = nil,
        reportedTotal: Int? = nil,
        reportedCached: Int? = nil,
        request: LLMRequest,
        outputText: String = "",
        reasoningText: String = "",
        toolCalls: [LLMToolCall] = [],
        emittedAnything: Bool = true
    ) -> LLMUsageRecord {
        let p = max(0, reportedPrompt ?? 0)
        let c = max(0, reportedCompletion ?? 0)
        let t = max(0, reportedTotal ?? 0)
        let rawCached = max(0, reportedCached ?? 0)

        guard emittedAnything || p > 0 || c > 0 || t > 0 else {
            return LLMUsageRecord(promptTokens: 0, completionTokens: 0, cachedTokens: 0)
        }

        let promptTokens: Int
        let completionTokens: Int
        if p > 0, c > 0 {
            promptTokens = p
            completionTokens = c
        } else if p > 0, t > p {
            promptTokens = p
            completionTokens = t - p
        } else if c > 0, t > c {
            promptTokens = t - c
            completionTokens = c
        } else {
            promptTokens = p > 0 ? p : estimatePromptTokens(for: request)
            let estimatedCompletion = estimateCompletionTokens(
                outputText: outputText,
                reasoningText: reasoningText,
                toolCalls: toolCalls
            )
            if c > 0 {
                completionTokens = c
            } else if t > promptTokens {
                completionTokens = t - promptTokens
            } else {
                completionTokens = estimatedCompletion
            }
        }
        let safePrompt = max(0, promptTokens)
        let safeCompletion = max(0, completionTokens)
        let safeCached = safePrompt > 0 ? min(safePrompt, rawCached) : 0
        return LLMUsageRecord(
            promptTokens: safePrompt,
            completionTokens: safeCompletion,
            cachedTokens: safeCached
        )
    }

    /// 优先采用服务端返回的 `usage` 总量；若仅返回一侧或未返回（如部分流式网关或中途停止），
    /// 则在已产生有效输出时按 `TokenEstimator` 补齐缺失侧或估算完整输入+输出消耗。
    static func resolveTotal(
        reportedPrompt: Int? = nil,
        reportedCompletion: Int? = nil,
        reportedTotal: Int? = nil,
        request: LLMRequest,
        outputText: String = "",
        reasoningText: String = "",
        toolCalls: [LLMToolCall] = [],
        emittedAnything: Bool = true
    ) -> Int {
        resolveRecord(
            reportedPrompt: reportedPrompt,
            reportedCompletion: reportedCompletion,
            reportedTotal: reportedTotal,
            request: request,
            outputText: outputText,
            reasoningText: reasoningText,
            toolCalls: toolCalls,
            emittedAnything: emittedAnything
        ).totalTokens
    }

    static func estimatePromptTokens(for request: LLMRequest) -> Int {
        var total = request.messages.reduce(0) { acc, msg in
            var count = msg.content.isEmpty ? 4 : TokenEstimator.estimate(msg.content)
            if let reasoning = msg.reasoningContent, !reasoning.isEmpty {
                count += TokenEstimator.estimate(reasoning)
            }
            if let calls = msg.toolCalls, !calls.isEmpty {
                for call in calls {
                    count += TokenEstimator.estimate(call.functionName + "\n" + call.arguments)
                }
            }
            return acc + count
        }
        if let tools = request.tools, !tools.isEmpty {
            for tool in tools {
                total += TokenEstimator.estimate(tool.name + "\n" + tool.description + "\n" + tool.parametersJSON)
            }
        }
        return max(0, total)
    }

    static func estimateCompletionTokens(
        outputText: String,
        reasoningText: String,
        toolCalls: [LLMToolCall]
    ) -> Int {
        var parts: [String] = []
        if !outputText.isEmpty {
            parts.append(outputText)
        }
        if !reasoningText.isEmpty {
            parts.append(reasoningText)
        }
        for call in toolCalls {
            parts.append(call.functionName + "\n" + call.arguments)
        }
        let joined = parts.joined(separator: "\n")
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return 0
        }
        return TokenEstimator.estimate(joined)
    }
}

protocol LLMClient: Sendable {
    /// 流式生成。调用方 `for try await` 消费。
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    /// 一次性生成，用于非流式输出或要求完整响应的任务。
    func complete(_ request: LLMRequest) async throws -> String
    /// 读取服务端可用模型，用于设置页的模型选择。
    func listModels() async throws -> [String]
    /// 连通性测试：发一条最短请求，失败即抛。
    func testConnection() async throws
}

extension LLMClient {
    /// 通用连通性探测：模型留空时读取列表验证鉴权，否则发送一条禁思考短请求。
    func probeConnection(
        provider: ProviderSetting,
        fallbackModel: String? = nil,
        maxTokens: Int = 64
    ) async throws {
        let resolved = provider.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let model: String
        if !resolved.isEmpty {
            model = resolved
        } else if let fallbackModel, !fallbackModel.isEmpty {
            model = fallbackModel
        } else {
            _ = try await listModels()
            return
        }
        let probe = LLMRequest(
            model: model,
            messages: [.user("ping")],
            stream: false,
            temperature: 0,
            maxTokens: maxTokens,
            thinkingIntent: .disabled
        )
        _ = try await complete(probe)
    }
}
