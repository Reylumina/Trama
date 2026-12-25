import CoreContextKit
import CoreModelKit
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
    static let defaultAIFlavorRules: String = """
    去AI味约束
    1. 对话：控制对白比例，非正面交锋以动作、神态与叙述推进为主；避免连续三轮以上无动作承托的一问一答，不借人物台词硬塞背景，能以画面和细节传达的信息不必说破。
    2. 语感：避免“我的意思是”“哦，得了吧”等翻译腔表达；减少被动句、冗长定语与连续“的/地”修饰，优先以连贯动词与自然汉语语序推进。
    3. 数字与量词：除必要设定与账目外，避免“两秒”“半寸”等机械精确刻度，亦勿反复堆砌“片刻、半晌、微微、两下、几步”等陈旧模糊词，以具体动作与环境变化交代时间与距离。
    4. 断句：避免“没停、没躲”“不退、不避”“快、准、狠”等刻意堆砌紧张感的破碎短句，使句长随场景节奏自然变化，保持行文连贯。
    5. 心理：避免“他感到一阵复杂的情绪”“空气仿佛凝固了”等抽离画面的总结式旁白，以具体举动、感官细节与即时反应呈现内心变化。
    """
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
    /// 正文字号（pt）。灵感页正文与气泡渲染时读它；设置页负责写入和预览。
    @Default<BodyFontSizeDefault> var bodyFontSize: Double

    // MARK: 长上下文预算

    /// 长上下文预算的出厂值。
    static let defaultInputBudgetTokens = 32_768
    static let defaultReservedOutputTokens = 30_000

    /// 上下文窗口大小（token）。默认按 `TokenEstimator.contextWindow(for:)` 的
    /// 估计值；用户改过就以这里的值为准。
    @DefaultZero var contextWindowTokens: Int
    /// 输入预算（token），出厂 32768。
    @Default<InputBudgetDefault> var inputBudgetTokens: Int
    /// 给输出预留的 token。预算 = 窗口 − 预留 − 安全余量。
    @Default<ReservedOutputDefault> var reservedOutputTokens: Int

    // MARK: 界面

    /// 把界面动画限制到 60 帧（省电、降发热）。
    @DefaultFalse var limitAnimationFrameRate: Bool
    @DefaultTrue var hapticsEnabled: Bool

    // MARK: 用量

    /// 累计 token 消耗（估算）。
    @DefaultZero var tokenUsageTotal: Int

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
        tokenUsageTotal: Int = 0,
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
        self.tokenUsageTotal = tokenUsageTotal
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
            model: model,
            contextWindowOverride: contextWindowOverride
        )
    }
}
