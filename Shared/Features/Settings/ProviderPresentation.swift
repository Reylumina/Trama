// 服务商与思考档位的展示层扩展：品牌图标、标题、符号与说明。
// 协议与模型规则留在 Shared/Core；本文件只承载界面展示语义。

import Foundation

extension ProviderKind {
    var displayName: String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .anthropic: return "Claude"
        case .gemini: return "Gemini"
        case .openAICompatible: return "自定义服务商"
        }
    }

    /// 设置页的服务商图标。OpenRouter 用分叉表示路由，OpenAI 兼容用机架。
    var symbolName: String {
        switch self {
        case .deepseek: return "sparkles"
        case .openRouter: return "arrow.triangle.branch"
        case .anthropic: return "sparkle"
        case .gemini: return "wand.and.stars.inverse"
        case .openAICompatible: return "server.rack"
        }
    }

    /// 官方品牌标的 asset 名；OpenAI 兼容默认回落到 OpenAI 图标。
    var logoAssetName: String? {
        logoAssetName(forBaseURL: nil)
    }

    /// 按协议与服务地址解析品牌图标（兼容标准 API 与各家 Token/Coding Plan 地址）。
    func logoAssetName(forBaseURL baseURL: String?) -> String? {
        switch self {
        case .deepseek: return "ProviderDeepSeek"
        case .openRouter: return "ProviderOpenRouter"
        case .anthropic: return "ProviderAnthropic"
        case .gemini: return "ProviderGemini"
        case .openAICompatible:
            return ProviderBrand.matchingBrand(baseURL: baseURL)?.assetName ?? "ProviderOpenAI"
        }
    }
}

extension ProviderBrand {
    var assetName: String {
        switch self {
        case .openAI: return "ProviderOpenAI"
        case .kimi: return "ProviderKimi"
        case .zai: return "ProviderZai"
        case .qwen: return "ProviderQwen"
        case .miniMax: return "ProviderMiniMax"
        case .hunyuan: return "ProviderHuanyuan"
        case .grok: return "ProviderGrok"
        case .ollama: return "ProviderOllama"
        case .openCode: return "ProviderOpenCode"
        case .commandCode: return "ProviderCommandCode"
        case .openDesign: return "ProviderOpenDesign"
        case .gemini: return "ProviderGemini"
        }
    }
}

extension OpenAICompatiblePreset {
    var title: String {
        switch self {
        case .custom: return "自定义"
        case .openAI: return "OpenAI"
        case .kimi: return "Kimi"
        case .zai: return "智谱 Z.ai"
        case .qwen: return "通义千问"
        case .miniMax: return "MiniMax"
        case .hunyuan: return "腾讯混元"
        case .grok: return "Grok"
        case .ollamaCloud: return "Ollama Cloud"
        case .openCodeGo: return "OpenCode Go"
        case .commandCode: return "Command Code"
        case .openDesign: return "OpenDesign"
        }
    }

    /// 各预设对应的官方品牌图标资源名。
    var logoAssetName: String {
        ProviderBrand.brand(for: self)?.assetName ?? "ProviderOpenAI"
    }
}

extension OpenAIWireProtocol {
    var title: String {
        switch self {
        case .chatCompletions: return "Chat Completions"
        case .responses: return "Responses API"
        case .anthropicMessages: return "Anthropic Messages"
        }
    }
}

extension ThinkingLevel {
    var displayName: String {
        switch self {
        case .off: return "关闭"
        case .minimal: return "极低"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "超高"
        case .max: return "最高"
        }
    }

    var shortTitle: String {
        switch self {
        case .off: return "关"
        case .minimal: return "微"
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .xhigh: return "极高"
        case .max: return "顶"
        }
    }
}

extension ThinkingSupport {
    /// 供设置页展示的选项标签。
    func label(for level: ThinkingLevel) -> String {
        if case .toggle = self, level != .off {
            return "开启"
        }
        return level.displayName
    }
}

extension ThinkingCapability {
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

/// 应用层默认会话存储：OpenCode 等需要会话亲和的网关跨启动复用同一标识。
final class UserDefaultsProviderSessionStore: ProviderSessionStore, @unchecked Sendable {
    static let shared = UserDefaultsProviderSessionStore()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func sessionIdentifier(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    func setSessionIdentifier(_ value: String, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}

extension ProviderSession {
    static var defaultStore: any ProviderSessionStore {
        UserDefaultsProviderSessionStore.shared
    }
}
