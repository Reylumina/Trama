import CoreContextKit
import CoreModelKit
import CoreRecallKit
import Foundation
import CoreLLMKit

/// 全局设置。落盘到 `Application Support/Muse/settings.json`。
struct AppSettings: Codable {
    @DefaultEmptyArray<ProviderSetting> var providers: [ProviderSetting]
    @DefaultEmptyString var activeProviderID: String
    /// 默认是否使用流式输出；关闭时走一次性请求。
    @DefaultTrue var streamByDefault: Bool

    // MARK: 提示词与技能

    /// 全局预设。正文原样注入，不加任何前后缀。
    @DefaultEmptyString var globalPreset: String
    /// 去 AI 味规则。渲染成「用户确认的写作偏好：\n<内容>」。
    @Default<AIFlavorRulesDefault> var aiFlavorRules: String
    /// 出厂默认去 AI 味规则。
    static let defaultAIFlavorRules: String = MusePromptConfig.defaultAIFlavorRules
    /// 是否在末尾注入「尾段风格锚定」。
    @DefaultTrue var reinforceStyleAtTail: Bool
    /// 历史思维链回灌策略。
    @Default<ReasoningPolicyDefault> var reasoningContextPolicy: ReasoningContextPolicy
    /// 长文是否允许模型调用原生只读全文精读工具；关闭后走高预算段落召回保底。
    @DefaultTrue var enableRecallTools: Bool
    /// 技能列表。启用的每条渲染成 `# <技能名>\n<内容>`。
    @Default<SkillsDefault> var skills: [Skill]

    // MARK: 外观

    /// 主题。设置页用 `.preferredColorScheme` 立刻生效。
    @Default<AppThemeDefault> var theme: AppTheme
    /// 浅色纸感杂志主题（同时联动暗黑策展深色态的暖墨与印章强调色）。
    @Default<LightPaperThemeDefault> var lightPaperTheme: LightPaperTheme
    /// 正文字号（pt），供灵感页正文与气泡渲染使用，由设置页写入和预览。
    @Default<BodyFontSizeDefault> var bodyFontSize: Double

    // MARK: 长上下文预算

    /// 长上下文预算的出厂值。
    static let defaultInputBudgetTokens = 32_768
    static let defaultReservedOutputTokens = 30_000

    /// 上下文窗口大小（token）。默认按 `ModelContextCatalog.contextWindow(for:)` 的值；
    /// 用户修改后以此处为准。
    @DefaultZero var contextWindowTokens: Int
    /// 输入预算（token），出厂 32768。
    @Default<InputBudgetDefault> var inputBudgetTokens: Int
    /// 给输出预留的 token。预算 = 窗口 − 预留 − 安全余量。
    @Default<ReservedOutputDefault> var reservedOutputTokens: Int

    // MARK: 界面

    /// 减弱界面动画（降低功耗与发热）。
    @DefaultFalse var limitAnimationFrameRate: Bool
    @DefaultTrue var hapticsEnabled: Bool

    enum AIFlavorRulesDefault: DefaultValueProvider {
        static let defaultValue = AppSettings.defaultAIFlavorRules
    }

    enum ReasoningPolicyDefault: DefaultValueProvider {
        static let defaultValue: ReasoningContextPolicy = .none
    }

    enum SkillsDefault: DefaultValueProvider {
        static var defaultValue: [Skill] { Skill.defaults }
    }

    enum AppThemeDefault: DefaultValueProvider {
        static let defaultValue: AppTheme = .system
    }

    enum LightPaperThemeDefault: DefaultValueProvider {
        static let defaultValue: LightPaperTheme = .oatPaper
    }

    enum BodyFontSizeDefault: DefaultValueProvider {
        static let defaultValue: Double = 17
    }

    enum InputBudgetDefault: DefaultValueProvider {
        static let defaultValue = AppSettings.defaultInputBudgetTokens
    }

    enum ReservedOutputDefault: DefaultValueProvider {
        static let defaultValue = AppSettings.defaultReservedOutputTokens
    }

    init(
        providers: [ProviderSetting]? = nil,
        activeProviderID: String = "",
        streamByDefault: Bool = true,
        theme: AppTheme = .system,
        lightPaperTheme: LightPaperTheme = .oatPaper,
        bodyFontSize: Double = 17,
        contextWindowTokens: Int = 0,
        inputBudgetTokens: Int = AppSettings.defaultInputBudgetTokens,
        reservedOutputTokens: Int = AppSettings.defaultReservedOutputTokens,
        limitAnimationFrameRate: Bool = false,
        hapticsEnabled: Bool = true,
        globalPreset: String = "",
        aiFlavorRules: String = AppSettings.defaultAIFlavorRules,
        skills: [Skill]? = nil,
        reinforceStyleAtTail: Bool = true,
        reasoningContextPolicy: ReasoningContextPolicy = .none,
        enableRecallTools: Bool = true
    ) {
        let defaults = providers ?? ProviderKind.allCases.map { ProviderSetting(kind: $0) }
        self.providers = defaults
        self.activeProviderID = activeProviderID.isEmpty
            ? (defaults.first?.id ?? "")
            : activeProviderID
        self.streamByDefault = streamByDefault
        self.theme = theme
        self.lightPaperTheme = lightPaperTheme
        self.bodyFontSize = bodyFontSize
        self.contextWindowTokens = contextWindowTokens
        self.inputBudgetTokens = inputBudgetTokens
        self.reservedOutputTokens = reservedOutputTokens
        self.limitAnimationFrameRate = limitAnimationFrameRate
        self.hapticsEnabled = hapticsEnabled
        self.globalPreset = globalPreset
        self.aiFlavorRules = aiFlavorRules
        self.skills = skills ?? Skill.defaults
        self.reinforceStyleAtTail = reinforceStyleAtTail
        self.reasoningContextPolicy = reasoningContextPolicy
        self.enableRecallTools = enableRecallTools
    }

    /// 设置页展示的可用输入预算：上下文窗口减去预留输出与 1024 token 安全余量。
    ///
    /// 计算失败时回退到手动输入预算，并保证不低于 1024。
    var promptBudgetTokens: Int {
        let model = activeProvider?.resolvedModel ?? ""
        let plan = try? PromptBudget.make(
            settings: self,
            model: model,
            contextWindowOverride: contextWindowTokens > 0 ? contextWindowTokens : nil
        )
        return plan?.effectiveInputBudget ?? max(1_024, inputBudgetTokens)
    }

    var activeProvider: ProviderSetting? {
        providers.first { $0.id == activeProviderID } ?? providers.first
    }

    var musePromptConfig: MusePromptConfig {
        let provider = activeProvider
        let supportsTools = provider.map { !$0.disablesNativeTools } ?? false
        let usesResponses = provider?.kind == .openAICompatible
            && provider?.effectiveWireProtocol == .responses
        return MusePromptConfig(
            globalPreset: globalPreset,
            aiFlavorRules: aiFlavorRules,
            skills: skills,
            reinforceStyleAtTail: reinforceStyleAtTail,
            reasoningContextPolicy: reasoningContextPolicy,
            enableRecallTools: enableRecallTools,
            providerSupportsTools: supportsTools,
            usesResponsesAPI: usesResponses
        )
    }
}

extension PromptBudget {
    static func make(
        settings: AppSettings,
        model: String,
        contextWindowOverride: Int? = nil
    ) throws -> PromptBudget {
        try make(
            inputBudgetTokens: settings.inputBudgetTokens,
            reservedOutputTokens: settings.reservedOutputTokens,
            contextWindow: contextWindowOverride ?? ModelContextCatalog.contextWindow(for: model)
        )
    }
}

extension AppSettings: StorableAppSettings {
    init() {
        self.init(providers: nil)
    }
}
