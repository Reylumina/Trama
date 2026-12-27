import CoreModelKit
import Foundation

/// LLM 供应方枚举；兼容端点统一收敛至 `.openAICompatible`。
///
/// 覆盖 DeepSeek、OpenRouter、Anthropic、Gemini 与 OpenAI 兼容自定义端点；
/// 具体兼容品牌由 `OpenAICompatiblePreset` 区分。
public enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case deepseek = "DEEPSEEK"
    case openRouter = "OPENROUTER"
    case anthropic = "ANTHROPIC"
    case gemini = "GEMINI"
    case openAICompatible = "OPENAI_COMPATIBLE"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .anthropic: return "Claude"
        case .gemini: return "Gemini"
        case .openAICompatible: return "自定义服务商"
        }
    }

    /// 默认服务地址。
    public var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .gemini: return "https://generativelanguage.googleapis.com"
        case .openAICompatible: return ""
        }
    }

    /// 新建供应方时的默认模型。
    public var defaultModel: String {
        ModelCatalog.latest(for: self) ?? ""
    }
}

/// 品牌语义标识；同一份关键词表同时驱动预设反推与品牌图标展示。
public enum ProviderBrand: String, Hashable, Sendable {
    case openAI
    case kimi
    case zai
    case qwen
    case miniMax
    case hunyuan
    case ollama
    case openCode
    case commandCode
    case openDesign
    case gemini

    private struct Rule {
        let brand: ProviderBrand
        let preset: OpenAICompatiblePreset?
        let keywords: [String]
    }

    private static let rules: [Rule] = [
        Rule(brand: .kimi, preset: .kimi, keywords: ["moonshot", "kimi"]),
        Rule(brand: .zai, preset: .zai, keywords: ["z.ai", "bigmodel.cn", "zhipuai"]),
        Rule(brand: .hunyuan, preset: .hunyuan, keywords: ["hunyuan", "huanyuan", "lkeap.cloud.tencent", "tencentcloudapi"]),
        Rule(brand: .qwen, preset: .qwen, keywords: ["dashscope", "qwen"]),
        Rule(brand: .miniMax, preset: .miniMax, keywords: ["minimaxi", "minimax"]),
        Rule(brand: .openCode, preset: .openCodeGo, keywords: ["opencode.ai", "opencode"]),
        Rule(brand: .commandCode, preset: .commandCode, keywords: ["commandcode", "command-code"]),
        Rule(brand: .openDesign, preset: .openDesign, keywords: ["opendesign", "open-design"]),
        Rule(brand: .ollama, preset: .ollamaCloud, keywords: ["ollama"]),
        Rule(brand: .gemini, preset: nil, keywords: ["generativelanguage.googleapis", "aiplatform.googleapis", "gemini"]),
        Rule(brand: .openAI, preset: .openAI, keywords: ["openai.com", "openai"]),
    ]

    public static func matchingBrand(baseURL: String?) -> ProviderBrand? {
        matchingRule(baseURL: baseURL)?.brand
    }

    public static func matchingPreset(baseURL: String?) -> OpenAICompatiblePreset? {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        let host = URL(string: raw)?.host?.lowercased() ?? raw
        let path = URL(string: raw)?.path.lowercased() ?? raw
        for preset in OpenAICompatiblePreset.allCases where preset != .custom {
            var candidateHosts: [String] = []
            if let presetHost = URL(string: preset.defaultBaseURL)?.host?.lowercased() {
                candidateHosts.append(presetHost)
            }
            if preset == .zai {
                candidateHosts.append("z.ai")
            }
            let matchedHost = candidateHosts.contains { candidate in
                host == candidate || host.hasSuffix("." + candidate)
            }
            guard matchedHost else { continue }
            if preset == .openCodeGo {
                // OpenCode 同一主机下按量付费（Zen）与订阅（Go）路径不同，仅精确 `/go` 路径段归 Go。
                let hasGoSegment = path.split(separator: "/").contains("go")
                if !hasGoSegment { continue }
            }
            return preset
        }
        return nil
    }

    public static func brand(for preset: OpenAICompatiblePreset) -> ProviderBrand? {
        rules.first { $0.preset == preset }?.brand
    }

    private static func matchingRule(
        baseURL: String?
    ) -> Rule? {
        guard let raw = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return nil
        }
        // 有合法 host 时只匹配 host，避免代理路径里出现 `/openai/` 等误判。
        let host = URL(string: raw)?.host?.lowercased() ?? ""
        let target = host.isEmpty ? raw : host
        for rule in rules {
            let matched = rule.keywords.contains { keyword in
                target == keyword
                    || target.hasSuffix("." + keyword)
                    || (!keyword.contains(".") && target.contains(keyword))
            }
            if matched {
                return rule
            }
        }
        return nil
    }
}

/// 「OpenAI 兼容」服务的显式预设。
public enum OpenAICompatiblePreset: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case custom
    case openAI
    case kimi
    case zai
    case qwen
    case miniMax
    case hunyuan
    case ollamaCloud
    case openCodeGo
    case commandCode
    case openDesign

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .custom: return "自定义"
        case .openAI: return "OpenAI"
        case .kimi: return "Kimi"
        case .zai: return "智谱 Z.ai"
        case .qwen: return "通义千问"
        case .miniMax: return "MiniMax"
        case .hunyuan: return "腾讯混元"
        case .ollamaCloud: return "Ollama Cloud"
        case .openCodeGo: return "OpenCode Go"
        case .commandCode: return "Command Code"
        case .openDesign: return "OpenDesign"
        }
    }

    /// 预设支持的各协议端点。键集合即支持的协议集合，地址即该协议的 API 根。
    public var endpoints: [OpenAIWireProtocol: String] {
        switch self {
        case .custom:
            return [:]
        case .openAI:
            return [
                .chatCompletions: "https://api.openai.com/v1",
                .responses: "https://api.openai.com/v1",
            ]
        case .kimi:
            return [
                .chatCompletions: "https://api.moonshot.cn/v1",
                .anthropicMessages: "https://api.moonshot.cn/anthropic",
            ]
        case .zai:
            return [
                .chatCompletions: "https://open.bigmodel.cn/api/paas/v4",
                .anthropicMessages: "https://open.bigmodel.cn/api/anthropic",
            ]
        case .qwen:
            return [
                .chatCompletions: "https://dashscope.aliyuncs.com/compatible-mode/v1",
                .anthropicMessages: "https://dashscope.aliyuncs.com/apps/anthropic",
            ]
        case .miniMax:
            return [
                .chatCompletions: "https://api.minimaxi.com/v1",
                .anthropicMessages: "https://api.minimaxi.com/anthropic",
            ]
        case .hunyuan:
            return [.chatCompletions: "https://api.hunyuan.cloud.tencent.com/v1"]
        case .ollamaCloud:
            return [
                .chatCompletions: "https://ollama.com/v1",
                .anthropicMessages: "https://ollama.com/v1",
            ]
        case .openCodeGo:
            return [
                .chatCompletions: "https://opencode.ai/inference/go/openai/v1",
                .responses: "https://opencode.ai/inference/go/openai/v1",
                .anthropicMessages: "https://opencode.ai/inference/go/anthropic/v1",
            ]
        case .commandCode:
            return [
                .chatCompletions: "https://api.commandcode.ai/provider/v1",
                .responses: "https://api.commandcode.ai/provider/v1",
                .anthropicMessages: "https://api.commandcode.ai/provider/v1",
            ]
        case .openDesign:
            return [
                .chatCompletions: "https://amr-link.open-design.ai/v1",
                .responses: "https://amr-link.open-design.ai/v1",
                .anthropicMessages: "https://amr-link.open-design.ai/v1",
            ]
        }
    }

    public var defaultBaseURL: String {
        endpoints[.chatCompletions] ?? ""
    }

    public var defaultModel: String {
        self == .openCodeGo ? "deepseek-v4.1-flash" : ""
    }

    /// 根据当前服务地址反推匹配的预设，未命中预设域名则视为「自定义」。
    public static func match(baseURL: String) -> OpenAICompatiblePreset {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return .custom }
        return ProviderBrand.matchingPreset(baseURL: trimmed) ?? .custom
    }

    /// 预设支持的底层协议矩阵，由端点表推导。
    public var supportedWireProtocols: [OpenAIWireProtocol] {
        if self == .custom { return OpenAIWireProtocol.allCases }
        return OpenAIWireProtocol.allCases.filter { endpoints[$0] != nil }
    }

    public func baseURL(for protocolKind: OpenAIWireProtocol) -> String {
        endpoints[protocolKind] ?? defaultBaseURL
    }

    /// 模型列表固定走 Chat 根地址；部分服务的 Anthropic 前缀不提供 `/models`。
    public var modelsBaseURL: String {
        defaultBaseURL
    }
}

/// 自定义服务商使用的底层接口协议：支持 Chat Completions、Responses API 与 Anthropic Messages。
public enum OpenAIWireProtocol: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case chatCompletions
    case responses
    case anthropicMessages

    public var id: String { rawValue }
}

/// 思考档位超集（按各服务商官方协议精确映射到对应线缆值）。
public enum ThinkingLevel: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case off
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    public static let fullOnLadder: [ThinkingLevel] = [.minimal, .low, .medium, .high, .xhigh, .max]

    public var id: String { rawValue }

    public var rank: Int {
        switch self {
        case .off: return 0
        case .minimal: return 1
        case .low: return 2
        case .medium: return 3
        case .high: return 4
        case .xhigh: return 5
        case .max: return 6
        }
    }

    public static func parse(_ raw: String) -> ThinkingLevel? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none", "disabled", "no_think":
            return .off
        case "minimal":
            return .minimal
        case "low":
            return .low
        case "medium":
            return .medium
        case "high":
            return .high
        case "xhigh":
            return .xhigh
        case "max":
            return .max
        default:
            return nil
        }
    }
}

/// 供应方配置。API Key 单独存 Keychain。
public struct ProviderSetting: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var kind: ProviderKind
    public var baseURL: String
    public var model: String
    public var temperature: Double
    public var maxTokens: Int
    public var stream: Bool
    public var enabled: Bool
    /// 思考档位（按当前服务商与协议能力自动归一化）。
    public var thinkingLevel: ThinkingLevel
    /// 绑定的自定义服务商端点，nil 时按地址反推。
    public var preset: OpenAICompatiblePreset?
    /// 自定义服务商使用的接口协议；nil 等同 `.chatCompletions`。
    public var wireProtocol: OpenAIWireProtocol?

    private enum CodingKeys: String, CodingKey {
        case id, kind, baseURL, model, temperature, maxTokens, stream, enabled
        case thinkingLevel, preset, wireProtocol
    }

    public init(
        id: String = UUID().uuidString,
        kind: ProviderKind,
        baseURL: String? = nil,
        model: String? = nil,
        temperature: Double = 0.2,
        maxTokens: Int = 30000,
        stream: Bool = true,
        enabled: Bool = true,
        thinkingLevel: ThinkingLevel = .off,
        preset: OpenAICompatiblePreset? = nil,
        wireProtocol: OpenAIWireProtocol? = nil
    ) {
        self.id = id
        self.kind = kind
        self.preset = preset
        let protocolKind = wireProtocol ?? .chatCompletions
        self.baseURL = baseURL ?? preset?.baseURL(for: protocolKind) ?? kind.defaultBaseURL
        let presetModel = preset?.defaultModel ?? ""
        self.model = model ?? (presetModel.isEmpty ? kind.defaultModel : presetModel)
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.stream = stream
        self.enabled = enabled
        self.thinkingLevel = thinkingLevel
        self.wireProtocol = wireProtocol
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(ProviderKind.self, forKey: .kind)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        let decodedPreset = try c.decodeIfPresent(OpenAICompatiblePreset.self, forKey: .preset)
        let decodedProtocol = try c.decodeIfPresent(OpenAIWireProtocol.self, forKey: .wireProtocol)
        self.preset = decodedPreset
        self.wireProtocol = decodedProtocol

        let storedBase = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        let protocolKind = decodedProtocol ?? .chatCompletions
        self.baseURL = storedBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (decodedPreset?.baseURL(for: protocolKind) ?? kind.defaultBaseURL)
            : storedBase

        let storedModel = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        if storedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let presetModel = decodedPreset?.defaultModel ?? ""
            self.model = presetModel.isEmpty ? kind.defaultModel : presetModel
        } else {
            self.model = storedModel
        }

        self.temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.2
        self.maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens) ?? 30000
        self.stream = try c.decodeIfPresent(Bool.self, forKey: .stream) ?? true
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true

        self.thinkingLevel = try c.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevel) ?? .off
    }

    /// 解析当前生效的自定义服务商端点；非该类型返回 nil。
    public var resolvedPreset: OpenAICompatiblePreset? {
        guard kind == .openAICompatible else { return nil }
        return preset ?? OpenAICompatiblePreset.match(baseURL: baseURLForDisplay)
    }

    /// 当前生效的底层接口协议（按各服务商支持的协议矩阵校验）。
    public var effectiveWireProtocol: OpenAIWireProtocol {
        guard let wireProtocol, supportedWireProtocols.contains(wireProtocol) else {
            return .chatCompletions
        }
        return wireProtocol
    }

    /// 列表与编辑页展示用名称：绑定具名端点时显示端点名称。
    public var displayTitle: String {
        if kind == .openAICompatible, let resolved = resolvedPreset, resolved != .custom {
            return resolved.title
        }
        return kind.displayName
    }

    /// 规范化后的生效思考档位。
    public func effectiveThinkingLevel(cache: ModelThinkingCache) -> ThinkingLevel {
        thinkingCapability(for: resolvedModel, cache: cache).normalize(thinkingLevel)
    }

    public var baseURLForDisplay: String {
        baseURL.isEmpty ? kind.defaultBaseURL : baseURL
    }

    /// 实际请求的模型名。
    ///
    /// 模型字段留空时依次回退到预设缺省模型、服务商目录中的最新模型。
    public var resolvedModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let preset = resolvedPreset, !preset.defaultModel.isEmpty {
            return preset.defaultModel
        }
        return ModelCatalog.latest(for: kind) ?? ""
    }

    /// 模型列表统一走预设的 Chat 根地址；自建代理沿用当前地址。
    public var modelsBaseURL: String {
        if let preset = resolvedPreset, preset != .custom, usesPresetDefaults(preset) {
            return preset.modelsBaseURL
        }
        return baseURLForDisplay
    }

    /// 实际发起请求的 API 根地址。
    ///
    /// 具名预设且地址未被用户改动时，按当前协议从预设端点表取地址，
    /// 避免界面字段与协议切换不同步；用户自填的代理地址原样使用。
    public var wireBaseURL: String {
        switch kind {
        case .deepseek:
            let current = baseURLForDisplay
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let chatDefault = "https://api.deepseek.com"
            let anthropicDefault = "https://api.deepseek.com/anthropic"
            let isDefault = current.isEmpty
                || current.caseInsensitiveCompare(chatDefault) == .orderedSame
                || current.caseInsensitiveCompare(anthropicDefault) == .orderedSame
            if isDefault {
                return effectiveWireProtocol == .anthropicMessages
                    ? anthropicDefault
                    : chatDefault
            }
            return baseURLForDisplay
        case .openAICompatible:
            if let preset = resolvedPreset, preset != .custom, usesPresetDefaults(preset) {
                return preset.baseURL(for: effectiveWireProtocol)
            }
            return baseURLForDisplay
        case .openRouter, .anthropic, .gemini:
            return baseURLForDisplay
        }
    }

    private func usesPresetDefaults(_ preset: OpenAICompatiblePreset) -> Bool {
        let current = baseURLForDisplay
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !current.isEmpty else { return true }
        return preset.endpoints.values.contains {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .caseInsensitiveCompare(current) == .orderedSame
        }
    }

    /// OpenCode Go 网关不声明原生只读工具，走本地检索回填。
    public var disablesNativeTools: Bool {
        resolvedPreset == .openCodeGo
    }

    /// 有效上下文窗口：优先取上游 `/models` 缓存参数，未命中时回退至本地兜底表。
    public func resolvedContextWindow(cache: ModelThinkingCache) -> Int {
        if let cached = cache.contextWindow(
            providerID: id,
            model: resolvedModel
        ) {
            return cached
        }
        return ModelContextCatalog.contextWindow(for: resolvedModel)
    }

    /// 判断服务地址是否为本地回环地址（本地服务免填 API Key）。
    public static func isLoopbackBaseURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let host = URL(string: trimmed)?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    /// 本地回环地址可不填 API Key，远程地址必填。
    public var requiresAPIKey: Bool {
        !Self.isLoopbackBaseURL(baseURLForDisplay)
    }

    /// 当前服务商允许选择的底层协议。
    public var supportedWireProtocols: [OpenAIWireProtocol] {
        switch kind {
        case .deepseek:
            return [.chatCompletions, .anthropicMessages]
        case .openAICompatible:
            return (resolvedPreset ?? .custom).supportedWireProtocols
        case .openRouter, .anthropic, .gemini:
            return [.chatCompletions]
        }
    }

    /// 切换底层协议时自动迁移已知默认地址，保留用户自定义的代理地址。
    public mutating func applyWireProtocol(_ next: OpenAIWireProtocol) {
        let previous = effectiveWireProtocol
        wireProtocol = next
        guard previous != next else { return }

        let current = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if kind == .deepseek {
            let chatDefault = "https://api.deepseek.com"
            let anthropicDefault = "https://api.deepseek.com/anthropic"
            if current.isEmpty || current.caseInsensitiveCompare(chatDefault) == .orderedSame
                || current.caseInsensitiveCompare(anthropicDefault) == .orderedSame {
                baseURL = next == .anthropicMessages ? anthropicDefault : chatDefault
            }
            return
        }
        if kind == .openAICompatible, let preset = resolvedPreset, preset != .custom {
            let prevDefault = preset.baseURL(for: previous)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let nextDefault = preset.baseURL(for: next)
            if current.isEmpty || current.caseInsensitiveCompare(prevDefault) == .orderedSame {
                baseURL = nextDefault
            }
        }
    }
}
