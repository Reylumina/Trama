import CoreModelKit
import Foundation

/// 服务商能力档案、思考档位规范与线路差异。

/// 思考能力形态。
enum ThinkingSupport: Equatable {
    /// 离散档位（`levels` 仅包含开启后的有效档位，不含 `.off`）。
    case discrete(levels: [ThinkingLevel], canDisable: Bool)
    /// 仅二元开关（关闭 / 开启，内部用 `.off` / `.high` 表示）。
    case toggle
    /// 不支持思考调节（或由服务端固定管理，客户端不传控制字段）。
    case unsupported

    var selectableLevels: [ThinkingLevel] {
        switch self {
        case .discrete(let levels, let canDisable):
            return canDisable ? [.off] + levels : levels
        case .toggle:
            return [.off, .high]
        case .unsupported:
            return []
        }
    }

    var canDisable: Bool {
        switch self {
        case .discrete(_, let canDisable): return canDisable
        case .toggle, .unsupported: return true
        }
    }

    /// 将任意存储档位归一化到当前能力范围内的有效档位。
    func normalize(_ level: ThinkingLevel) -> ThinkingLevel {
        switch self {
        case .unsupported:
            return .off
        case .toggle:
            return level == .off ? .off : .high
        case .discrete(let levels, let canDisable):
            guard !levels.isEmpty else { return .off }
            if level == .off {
                return canDisable ? .off : levels[0]
            }
            if levels.contains(level) {
                return level
            }
            return levels.min { lhs, rhs in
                let dl = abs(lhs.rank - level.rank)
                let dr = abs(rhs.rank - level.rank)
                return dl != dr ? dl < dr : lhs.rank > rhs.rank
            } ?? levels[0]
        }
    }

    /// 供设置页展示的选项标签。
    func label(for level: ThinkingLevel) -> String {
        if case .toggle = self, level != .off {
            return "开启"
        }
        return level.displayName
    }
}

/// 各协议与服务商在请求体中的思考参数线缆格式。
enum ThinkingWireFormat: Equatable {
    case none
    case openAIChatEffort(emitNoneWhenOff: Bool)
    case openAIResponses
    case openRouterReasoning
    case deepSeekChat
    case glmChat
    case kimiChat
    case qwenChat
    case hunyuanChat
    case anthropicAdaptive
    case anthropicEffortOnly
    case anthropicEnabledToggle
    case geminiThinkingConfig
}

/// 协议级思考互斥约束。
struct ThinkingConstraints: Equatable {
    var forbidsThinkingWithForcedToolChoice: Bool = false
    var forbidsTemperatureWhenThinking: Bool = false
}

/// 服务商、协议与模型的思考能力档案。
struct ThinkingCapability: Equatable {
    var support: ThinkingSupport
    var wireFormat: ThinkingWireFormat
    var constraints: ThinkingConstraints

    var selectableLevels: [ThinkingLevel] { support.selectableLevels }
    var isSupported: Bool { support != .unsupported }

    func normalize(_ level: ThinkingLevel) -> ThinkingLevel {
        support.normalize(level)
    }

    func label(for level: ThinkingLevel) -> String {
        support.label(for: level)
    }

    /// 设置页档位说明。
    var footnote: String? {
        switch support {
        case .discrete(let levels, false):
            let minLabel = levels.first?.displayName ?? "低"
            return "内置思考模型不可关闭，最低档位为\(minLabel)。"
        case .toggle:
            return "此模型仅支持思考开关，不区分档位。"
        case .unsupported:
            return "此端点由服务端固定控制或不支持思考调节。"
        case .discrete:
            return nil
        }
    }
}

/// 请求侧思考意图。
enum ThinkingIntent: Equatable {
    /// 遵循服务商当前配置（续写、改写等主路径）。
    case inherit
    /// 明确关闭思考（结构化抽取、摘要与连通性探测等辅助任务）。
    case disabled
    /// 至少达到指定档位（高推理任务保底）。
    case atLeast(ThinkingLevel)
}

/// 思考配置裁决结果。
struct ResolvedThinking: Equatable {
    var level: ThinkingLevel
    var wireFormat: ThinkingWireFormat
    var constraints: ThinkingConstraints
    var omitThinking: Bool
    var forceThinkingDisabledLiteral: Bool

    var isEnabled: Bool { level != .off }

    var shouldSendTemperature: Bool {
        switch wireFormat {
        case .anthropicAdaptive, .anthropicEffortOnly, .anthropicEnabledToggle:
            return false
        default:
            break
        }
        if isEnabled && constraints.forbidsTemperatureWhenThinking { return false }
        return true
    }

    /// 输出给 Chat Completions / Responses / Anthropic 协议的精确 `effort` 字符串。
    var wireEffort: String {
        guard isEnabled else { return "none" }
        return level.rawValue
    }

    /// 输出给 Gemini `thinkingConfig.thinkingLevel` 的枚举字符串。
    var geminiWireLevel: String {
        switch level {
        case .off, .minimal: return "MINIMAL"
        case .low: return "LOW"
        case .medium: return "MEDIUM"
        case .high: return "HIGH"
        case .xhigh, .max: return "XHIGH"
        }
    }
}

/// 思考配置裁决器。
enum ThinkingResolver {
    static func resolve(
        intent: ThinkingIntent,
        provider: ProviderSetting,
        model: String? = nil,
        forcesTool: Bool = false,
        omitThinking: Bool = false,
        forceThinkingDisabledLiteral: Bool = false
    ) -> ResolvedThinking {
        let effectiveModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let capability = effectiveModel.isEmpty
            ? provider.thinkingCapability
            : provider.thinkingCapability(for: effectiveModel)
        if forceThinkingDisabledLiteral || omitThinking {
            return ResolvedThinking(
                level: .off,
                wireFormat: capability.wireFormat,
                constraints: capability.constraints,
                omitThinking: omitThinking,
                forceThinkingDisabledLiteral: forceThinkingDisabledLiteral
            )
        }

        if forcesTool && capability.constraints.forbidsThinkingWithForcedToolChoice {
            return ResolvedThinking(
                level: .off,
                wireFormat: capability.wireFormat,
                constraints: capability.constraints,
                omitThinking: false,
                forceThinkingDisabledLiteral: false
            )
        }

        let desired: ThinkingLevel
        let baseLevel = capability.normalize(provider.thinkingLevel)
        switch intent {
        case .disabled:
            desired = .off
        case .inherit:
            desired = baseLevel
        case .atLeast(let floor):
            desired = baseLevel.rank >= floor.rank ? baseLevel : floor
        }

        let resolvedLevel = capability.normalize(desired)
        return ResolvedThinking(
            level: resolvedLevel,
            wireFormat: capability.wireFormat,
            constraints: capability.constraints,
            omitThinking: false,
            forceThinkingDisabledLiteral: false
        )
    }
}

/// Anthropic Messages 协议的鉴权头。
enum MessagesAuth: Equatable {
    /// `x-api-key`：Anthropic 原生及各 Claude 兼容网关。
    case xApiKey
    /// `Authorization: Bearer`：MiniMax、OpenDesign 的 Messages 端点。
    case bearer
}

/// 供应方协议线路配置。
struct ProviderRequestStyle {
    var isDeepSeek: Bool
    var sendsStreamOptions: Bool
    /// 需要发送的会话头名称；OpenCode Go 为 `x-opencode-session`。
    var sessionHeader: String?
    /// 是否附带 `X-Session-Affinity`，帮助支持会话亲和的网关命中前缀缓存。
    var sendsSessionAffinity: Bool
    /// Messages 协议使用的鉴权头。
    var messagesAuth: MessagesAuth
    var thinkingCapability: ThinkingCapability
}

/// OpenCode Go 的路由会话标识。
enum ProviderSession {
    static func identifier(for providerID: String) -> String {
        let key = AppStorageKey.providerSessionID(providerID)
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }
}

extension ProviderSetting {
    /// 思考能力档案（优先使用 `/models` 拉取到的模型能力，未返回时按服务商与协议基线）。
    var thinkingCapability: ThinkingCapability {
        thinkingCapability(for: resolvedModel)
    }

    func thinkingCapability(for model: String) -> ThinkingCapability {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmed.isEmpty ? resolvedModel : trimmed
        var capability: ThinkingCapability
        switch kind {
        case .deepseek:
            capability = Self.deepSeekCapability(wireProtocol: effectiveWireProtocol)
        case .anthropic:
            capability = Self.anthropicCapability()
        case .gemini:
            capability = Self.geminiCapability(for: effectiveModel)
        case .openRouter:
            capability = Self.openRouterCapability(for: effectiveModel)
        case .openAICompatible:
            capability = Self.openAICompatibleCapability(
                preset: resolvedPreset ?? .custom,
                wireProtocol: effectiveWireProtocol,
                model: effectiveModel
            )
        }

        if let spec = ModelThinkingCache.shared.spec(providerID: id, model: effectiveModel) {
            capability = Self.applyingRemoteSpec(spec, to: capability)
        }
        return Self.sanitized(capability)
    }

    /// 请求线路配置。
    var requestStyle: ProviderRequestStyle {
        let deepSeek = kind == .deepseek
        let preset = resolvedPreset
        let bearerMessages = preset == .miniMax || preset == .openDesign

        var style = ProviderRequestStyle(
            isDeepSeek: deepSeek,
            sendsStreamOptions: !deepSeek,
            sessionHeader: nil,
            sendsSessionAffinity: !deepSeek,
            messagesAuth: bearerMessages ? .bearer : .xApiKey,
            thinkingCapability: thinkingCapability
        )

        if preset == .openCodeGo {
            style.sessionHeader = "x-opencode-session"
            style.sendsStreamOptions = false
            style.sendsSessionAffinity = false
        }
        return style
    }

    private static func openAICompatibleCapability(
        preset: OpenAICompatiblePreset,
        wireProtocol: OpenAIWireProtocol,
        model: String
    ) -> ThinkingCapability {
        switch wireProtocol {
        case .anthropicMessages:
            return anthropicModeCapability(for: preset, model: model)
        case .responses:
            return responsesModeCapability(for: preset, model: model)
        case .chatCompletions:
            return chatModeCapability(for: preset, model: model)
        }
    }

    private static func anthropicModeCapability(
        for preset: OpenAICompatiblePreset,
        model: String
    ) -> ThinkingCapability {
        let baseConstraints = ThinkingConstraints(
            forbidsThinkingWithForcedToolChoice: true,
            forbidsTemperatureWhenThinking: true
        )
        let defaultSupport = ThinkingSupport.discrete(
            levels: [.low, .medium, .high, .xhigh, .max],
            canDisable: true
        )
        switch preset {
        case .miniMax:
            // MiniMax /anthropic/v1/messages 使用 output_config.effort，不可关闭。
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: false),
                wireFormat: .anthropicEffortOnly,
                constraints: baseConstraints
            )
        case .kimi:
            // Kimi /anthropic 端点内置思考默认开启，注入冲突块或关闭开关会报 400。
            return ThinkingCapability(
                support: .unsupported,
                wireFormat: .none,
                constraints: baseConstraints
            )
        case .zai, .qwen, .ollamaCloud:
            // 智谱 / Qwen / Ollama 的 Anthropic 兼容层仅支持基础开关语义，不透传 output_config.effort。
            return ThinkingCapability(
                support: .toggle,
                wireFormat: .anthropicEnabledToggle,
                constraints: baseConstraints
            )
        case .openAI, .hunyuan, .grok:
            return ThinkingCapability(
                support: defaultSupport,
                wireFormat: .anthropicAdaptive,
                constraints: baseConstraints
            )
        case .openCodeGo, .commandCode, .openDesign, .custom:
            return ThinkingCapability(
                support: gatewayModelSupport(for: model, wireProtocol: .anthropicMessages) ?? defaultSupport,
                wireFormat: .anthropicAdaptive,
                constraints: baseConstraints
            )
        }
    }

    private static func responsesModeCapability(
        for preset: OpenAICompatiblePreset,
        model: String
    ) -> ThinkingCapability {
        let constraints = ThinkingConstraints(forbidsTemperatureWhenThinking: true)
        let defaultSupport = ThinkingSupport.discrete(
            levels: preset == .grok
                ? [.low, .medium, .high, .xhigh]
                : [.low, .medium, .high, .xhigh, .max],
            canDisable: true
        )
        let support: ThinkingSupport
        switch preset {
        case .openAI:
            support = openAIActiveModelSupport(for: model, wireProtocol: .responses) ?? defaultSupport
        case .openCodeGo, .commandCode, .openDesign, .custom:
            support = gatewayModelSupport(for: model, wireProtocol: .responses) ?? defaultSupport
        default:
            support = defaultSupport
        }
        return ThinkingCapability(
            support: support,
            wireFormat: .openAIResponses,
            constraints: constraints
        )
    }

    private static func chatModeCapability(
        for preset: OpenAICompatiblePreset,
        model: String
    ) -> ThinkingCapability {
        switch preset {
        case .openAI:
            let fallback = ThinkingSupport.discrete(
                levels: [.low, .medium, .high, .xhigh],
                canDisable: true
            )
            return ThinkingCapability(
                support: openAIActiveModelSupport(for: model, wireProtocol: .chatCompletions) ?? fallback,
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        case .openCodeGo, .commandCode, .openDesign:
            let fallback = ThinkingSupport.discrete(
                levels: [.low, .medium, .high, .xhigh, .max],
                canDisable: true
            )
            return ThinkingCapability(
                support: gatewayModelSupport(for: model, wireProtocol: .chatCompletions) ?? fallback,
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        case .custom:
            let fallback = ThinkingSupport.discrete(
                levels: [.low, .medium, .high, .xhigh, .max],
                canDisable: true
            )
            return ThinkingCapability(
                support: gatewayModelSupport(for: model, wireProtocol: .chatCompletions) ?? fallback,
                wireFormat: .openAIChatEffort(emitNoneWhenOff: false),
                constraints: ThinkingConstraints()
            )
        case .grok:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        case .miniMax:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: false),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: false),
                constraints: ThinkingConstraints()
            )
        case .zai:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .high, .max], canDisable: false),
                wireFormat: .glmChat,
                constraints: ThinkingConstraints()
            )
        case .kimi:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .high, .max], canDisable: false),
                wireFormat: .kimiChat,
                constraints: ThinkingConstraints()
            )
        case .qwen:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true),
                wireFormat: .qwenChat,
                constraints: ThinkingConstraints()
            )
        case .hunyuan:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .max], canDisable: true),
                wireFormat: .hunyuanChat,
                constraints: ThinkingConstraints()
            )
        case .ollamaCloud:
            return ThinkingCapability(
                support: .discrete(levels: [.low, .medium, .high, .max], canDisable: true),
                wireFormat: .openAIChatEffort(emitNoneWhenOff: true),
                constraints: ThinkingConstraints()
            )
        }
    }

    static func openAIActiveModelSupport(
        for model: String,
        wireProtocol: OpenAIWireProtocol
    ) -> ThinkingSupport? {
        var name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("openai/") {
            name.removeFirst("openai/".count)
        }
        guard name.contains("gpt-6") else { return nil }
        if name.contains("astra") {
            if wireProtocol == .responses {
                return .discrete(
                    levels: [.low, .medium, .high, .xhigh, .max],
                    canDisable: false
                )
            }
            return .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: false)
        }
        if name.contains("sol") {
            return .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: false)
        }
        if name.contains("luna") {
            return .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true)
        }
        return nil
    }

    private static func gatewayModelSupport(
        for model: String,
        wireProtocol: OpenAIWireProtocol
    ) -> ThinkingSupport? {
        let name = model.lowercased()
        if name.contains("deepseek") {
            return .discrete(levels: [.low, .high, .max], canDisable: true)
        }
        if name.contains("gemini-4") || name.contains("gemini-helium") {
            return geminiActiveSupport(for: model)
        }
        if let gpt = openAIActiveModelSupport(for: model, wireProtocol: wireProtocol) {
            return gpt
        }
        if name.contains("grok") {
            return .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true)
        }
        if name.contains("qwen") {
            return .discrete(levels: [.low, .medium, .high, .xhigh], canDisable: true)
        }
        if name.contains("hunyuan") {
            return .discrete(levels: [.low, .medium, .high, .max], canDisable: true)
        }
        return nil
    }

    private static func deepSeekCapability(wireProtocol: OpenAIWireProtocol) -> ThinkingCapability {
        let support = ThinkingSupport.discrete(levels: [.low, .high, .max], canDisable: true)
        if wireProtocol == .anthropicMessages {
            return ThinkingCapability(
                support: support,
                wireFormat: .anthropicAdaptive,
                constraints: ThinkingConstraints(
                    forbidsThinkingWithForcedToolChoice: true,
                    forbidsTemperatureWhenThinking: true
                )
            )
        }
        return ThinkingCapability(
            support: support,
            wireFormat: .deepSeekChat,
            constraints: ThinkingConstraints()
        )
    }

    private static func anthropicCapability() -> ThinkingCapability {
        ThinkingCapability(
            support: .discrete(levels: [.low, .medium, .high, .xhigh, .max], canDisable: true),
            wireFormat: .anthropicAdaptive,
            constraints: ThinkingConstraints(
                forbidsThinkingWithForcedToolChoice: true,
                forbidsTemperatureWhenThinking: true
            )
        )
    }

    private static func geminiCapability(for model: String) -> ThinkingCapability {
        ThinkingCapability(
            support: geminiActiveSupport(for: model),
            wireFormat: .geminiThinkingConfig,
            constraints: ThinkingConstraints(forbidsThinkingWithForcedToolChoice: true)
        )
    }

    private static func geminiActiveSupport(for model: String) -> ThinkingSupport {
        let name = model.lowercased()
        let extended = name.contains("neon") || name.contains("hydrogen") || name.contains("helium")
        return .discrete(
            levels: extended ? [.low, .medium, .high, .xhigh] : [.low, .medium, .high],
            canDisable: false
        )
    }

    private static func openRouterCapability(for model: String) -> ThinkingCapability {
        let support = gatewayModelSupport(for: model, wireProtocol: .chatCompletions)
            ?? .discrete(levels: ThinkingLevel.fullOnLadder, canDisable: true)
        return ThinkingCapability(
            support: support,
            wireFormat: .openRouterReasoning,
            constraints: ThinkingConstraints()
        )
    }

    private static func applyingRemoteSpec(
        _ spec: RemoteThinkingSpec,
        to capability: ThinkingCapability
    ) -> ThinkingCapability {
        var next = capability
        if !spec.supportsReasoning {
            next.support = .unsupported
            next.wireFormat = .none
            return next
        }
        let remoteLevels = orderedOnLevels(spec.levels ?? [])
        if !remoteLevels.isEmpty {
            let allowOff = spec.canDisable ?? capability.support.canDisable
            next.support = .discrete(levels: remoteLevels, canDisable: allowOff)
        } else if let remoteCanDisable = spec.canDisable {
            let fallback = onLevels(of: capability.support)
            next.support = .discrete(
                levels: fallback.isEmpty ? ThinkingLevel.fullOnLadder : fallback,
                canDisable: remoteCanDisable
            )
        }
        return next
    }

    private static func sanitized(_ capability: ThinkingCapability) -> ThinkingCapability {
        var next = capability
        if case .discrete(let levels, let canDisable) = next.support {
            let normalized = orderedOnLevels(levels)
            next.support = .discrete(
                levels: normalized.isEmpty ? ThinkingLevel.fullOnLadder : normalized,
                canDisable: canDisable
            )
        }
        return next
    }

    private static func onLevels(of support: ThinkingSupport) -> [ThinkingLevel] {
        switch support {
        case .discrete(let levels, _):
            return orderedOnLevels(levels)
        case .toggle:
            return [.high]
        case .unsupported:
            return []
        }
    }

    private static func orderedOnLevels(_ levels: [ThinkingLevel]) -> [ThinkingLevel] {
        var seen = Set<ThinkingLevel>()
        return levels
            .filter { $0 != .off && seen.insert($0).inserted }
            .sorted { $0.rank < $1.rank }
    }
}
