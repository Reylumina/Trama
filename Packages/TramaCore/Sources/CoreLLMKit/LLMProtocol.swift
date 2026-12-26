import CoreContextKit
import CoreModelKit
import Foundation

/// 原生响应格式契约：文本、JSON 对象或带 JSON Schema 的严格结构化输出。
public enum LLMResponseFormat: Sendable, Equatable {
    case text
    case jsonObject
    case jsonSchema(name: String, schema: JSONValue, strict: Bool = true)
}

/// 一次聊天补全请求。
///
/// 请求体包含基础模型、消息与采样字段；思考档位非关闭时按服务商协议追加推理参数。
public struct LLMRequest: Sendable {
    public var model: String
    public var messages: [LLMMessage]
    public var stream: Bool
    public var temperature: Double
    public var maxTokens: Int
    /// 思考意图（默认跟随服务商配置）。
    public var thinkingIntent: ThinkingIntent
    /// 是否发送 `stream_options: {include_usage: true}`。
    public var sendStreamOptions: Bool
    /// 幂等键，进 `Idempotency-Key` 头。非空才发。
    public var attemptId: String?
    /// 输出因 `finish_reason=length` 被截断时是否直接报错。
    /// 结构化 JSON 任务要求完整输出，截断内容禁止作为有效结果解析。
    public var failOnLength: Bool
    /// 工具定义；非空时序列化 `tools`。
    public var tools: [LLMToolDefinition]?
    /// 强制指定函数调用名；非空时序列化 `tool_choice`。
    public var toolChoiceName: String?
    /// 是否允许并行工具调用；非 nil 时序列化 `parallel_tool_calls`。
    public var parallelToolCalls: Bool?
    /// 本次请求不发送任何 `thinking`/`reasoning` 字段（用于 400 后剥离不支持参数的降级重试）。
    public var omitThinking: Bool
    /// 400 重试时无条件附带 `"thinking": {"type": "disabled"}`。
    public var forceThinkingDisabledLiteral: Bool
    /// Responses API 顶层 `instructions` 承载的本轮尾部预设锚定，不进入 `input` 消息流。
    public var ephemeralTailInstruction: String?
    /// Responses API 稳定路由缓存键，随书稿冻结前缀保持稳定。
    public var promptCacheKey: String?
    /// Anthropic 稳定断点是否请求 1 小时缓存 TTL。
    public var extendedCacheTTL: Bool
    /// 消息尾部是否为断流续写三元组 `[user, assistant(fragment), user(continue)]`。
    public var hasContinuationTailTuple: Bool
    /// 原生响应格式；非 nil 时按各服务商协议编码结构化输出字段。
    public var responseFormat: LLMResponseFormat? = nil

    public init(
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
        extendedCacheTTL: Bool = false,
        hasContinuationTailTuple: Bool = false,
        responseFormat: LLMResponseFormat? = nil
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
        self.hasContinuationTailTuple = hasContinuationTailTuple
        self.responseFormat = responseFormat
    }

    public var hasForcedToolChoice: Bool {
        !(tools?.isEmpty ?? true)
            && !(toolChoiceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public func resolveThinking(for provider: ProviderSetting) -> ResolvedThinking {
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
    public func jsonBody(provider: ProviderSetting) -> Data {
        OpenAICompatibleClient.requestBody(for: self, provider: provider)
    }
}

/// 单次 LLM 请求的结构化 Token 用量记录（含缓存命中量），替代全局可变统计读取。
public struct LLMUsageRecord: Sendable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let cachedTokens: Int
    public var totalTokens: Int { promptTokens + completionTokens }

    public init(promptTokens: Int, completionTokens: Int, cachedTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
    }
}

/// 单次 LLM 请求的 Token 用量统计与本地估算回退。
public enum LLMTokenUsage {
    public struct CacheStats: Sendable, Equatable {
        public var requestsWithUsage: Int = 0
        public var totalPromptTokens: Int = 0
        public var totalCachedPromptTokens: Int = 0
        public var lastProvider: String = ""
        public var lastPromptTokens: Int = 0
        public var lastCachedTokens: Int = 0

        public var hitRate: Double {
            totalPromptTokens > 0 ? Double(totalCachedPromptTokens) / Double(totalPromptTokens) : 0
        }
    }

    private static let cacheStats = LockedState(initialState: CacheStats())

    public static func recordCacheObservation(
        provider: String,
        promptTokens: Int,
        cachedTokens: Int
    ) {
        guard promptTokens > 0 || cachedTokens > 0 else { return }
        let safePrompt = max(0, promptTokens)
        let safeCached = safePrompt > 0 ? min(safePrompt, max(0, cachedTokens)) : max(0, cachedTokens)
        cacheStats.withLock { stats in
            stats.requestsWithUsage += 1
            stats.totalPromptTokens += safePrompt
            stats.totalCachedPromptTokens += safeCached
            stats.lastProvider = provider
            stats.lastPromptTokens = safePrompt
            stats.lastCachedTokens = safeCached
        }
    }

    public static func currentCacheStats() -> CacheStats {
        cacheStats.withLock { $0 }
    }

    /// 非流式路径统一收口：记录缓存命中观测、解析用量并回调调用方。
    @discardableResult
    public static func recordAndReport(
        providerKind: String,
        reportedPrompt: Int? = nil,
        reportedCompletion: Int? = nil,
        reportedTotal: Int? = nil,
        reportedCached: Int? = nil,
        request: LLMRequest,
        outputText: String = "",
        reasoningText: String = "",
        toolCalls: [LLMToolCall] = [],
        emittedAnything: Bool = true,
        onUsage: (@Sendable (LLMUsageRecord) -> Void)?
    ) -> LLMUsageRecord {
        if let prompt = reportedPrompt, prompt > 0 {
            recordCacheObservation(
                provider: providerKind,
                promptTokens: prompt,
                cachedTokens: reportedCached ?? 0
            )
        }
        let record = resolveRecord(
            reportedPrompt: reportedPrompt,
            reportedCompletion: reportedCompletion,
            reportedTotal: reportedTotal,
            reportedCached: reportedCached,
            request: request,
            outputText: outputText,
            reasoningText: reasoningText,
            toolCalls: toolCalls,
            emittedAnything: emittedAnything
        )
        if record.totalTokens > 0 {
            onUsage?(record)
        }
        return record
    }

    /// 优先采用服务端返回的 `usage` 拆分量；若仅返回一侧或未返回（如部分流式网关或中途停止），
    /// 则在已产生有效输出时按 `TokenEstimator` 补齐缺失侧，返回结构化 `LLMUsageRecord`。
    public static func resolveRecord(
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
    public static func resolveTotal(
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

    public static func estimatePromptTokens(for request: LLMRequest) -> Int {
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

    public static func estimateCompletionTokens(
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

public protocol LLMClient: Sendable {
    /// 流式生成。调用方 `for try await` 消费。
    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error>
    /// 一次性生成，用于非流式输出或要求完整响应的任务。
    func complete(_ request: LLMRequest) async throws -> String
    /// 读取服务端可用模型，用于设置页的模型选择。
    func listModels() async throws -> [String]
    /// 连通性测试：发一条最短请求，失败即抛。
    func testConnection() async throws
}

public extension LLMClient {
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
