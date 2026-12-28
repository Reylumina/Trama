import CoreContextKit
import CoreLLMKit
import CoreModelKit
import CoreNarrativeKit
import Foundation

/// 全局设置。落盘到 `Application Support/Trama/settings.json`。
struct AppSettings: Codable {
    /// 外部备份缺少 `providers` 时解码为空数组，由 `Archive.mergeSettings` 保留本机列表，
    /// 避免生成新 UUID 导致 Keychain 中已存 API Key 失配。
    @DefaultEmptyArray<ProviderSetting> var providers: [ProviderSetting]
    @DefaultEmptyString var activeProviderID: String
    /// 语料收集库开关：控制写作上下文是否注入语料文风范例。
    @DefaultFalse var corpusEnabled: Bool
    /// 关闭流式时走一次性请求。
    @DefaultTrue var streamByDefault: Bool
    /// 宇宙层：跨项目共享的设定。
    @DefaultEmptyArray<UniverseEntry> var universeEntries: [UniverseEntry]
    /// 当前书项目启用的宇宙条目集合（单项目配置保存在 ProjectPayload 中，
    /// 此处存储全局启用的默认集合）。
    @DefaultEmptyArray<String> var enabledUniverseEntryIDs: [String]

    // MARK: 提示词集成管理器

    /// 全局预设。正文原样注入，不加任何前后缀。
    @DefaultEmptyString var globalPreset: String
    /// 去 AI 味规则。渲染为「用户确认的写作偏好：\n<内容>」。
    @Default<AIFlavorRulesDefault> var aiFlavorRules: String
    /// 出厂默认去 AI 味规则。
    static let defaultAIFlavorRules: String = NarrativePromptConfig.defaultAIFlavorRules
    /// 是否在提示词末尾注入「尾段风格锚定」，强化全局预设与文风约束。
    @DefaultTrue var reinforceStyleAtTail: Bool
    /// 采纳正文后是否在后台静默运行 Sleep-Time 状态与伏笔同步子 Agent。
    @DefaultTrue var sleepTimeStateSync: Bool
    /// 后台检测到换场或叙事层切换时，自动收起前场正文与旧气泡（保留本地历史并可一键还原）。
    @DefaultTrue var autoSceneContextPruning: Bool
    /// 历史思维链回灌策略。
    @Default<ReasoningPolicyDefault> var reasoningContextPolicy: ReasoningContextPolicy
    /// 是否允许写作时调用只读查前文工具（实验项；默认关闭，由本地 BM25F 预检直出）。
    @DefaultFalse var enableWriterReadOnlyTools: Bool
    /// 技能列表。启用的每条渲染成 `# <技能名>\n<内容>`。
    @Default<SkillsDefault> var skills: [Skill]
    /// 语料收集库列表（平铺多库结构）。
    @DefaultEmptyArray<CorpusLibrary> var corpusLibraries: [CorpusLibrary]

    // MARK: 外观

    /// 主题。设置页通过 `.preferredColorScheme` 立即生效。
    @Default<AppThemeDefault> var theme: AppTheme
    /// 浅色纸感杂志主题（同时联动暗黑策展深色态的暖墨与印章强调色）。
    @Default<LightPaperThemeDefault> var lightPaperTheme: LightPaperTheme
    /// 正文字号（pt），供写作台和阅读页渲染使用，由设置页写入和预览。
    @Default<BodyFontSizeDefault> var bodyFontSize: Double

    // MARK: 长上下文预算

    /// 长上下文预算的出厂值；存档合并与备份摘要据此判断是否被改过。
    static let defaultInputBudgetTokens = 32_768
    static let defaultReservedOutputTokens = 30_000

    /// 上下文窗口大小（token），默认取 `ModelContextCatalog.contextWindow(for:)` 的值，
    /// 用户修改后以此处为准。
    @DefaultZero var contextWindowTokens: Int
    /// 输入预算（token），出厂 32768。
    @Default<InputBudgetDefault> var inputBudgetTokens: Int
    /// 给输出预留的 token。预算 = 窗口 − 预留 − 安全余量。
    @Default<ReservedOutputDefault> var reservedOutputTokens: Int

    // MARK: 界面

    /// 减弱界面动画（降低功耗与发热）。
    @DefaultFalse var limitAnimationFrameRate: Bool
    /// 触感反馈。
    @DefaultTrue var hapticsEnabled: Bool

    /// 「世界更新模型」：为自动世界更新与档案提取单独指定供应方，留空则复用当前供应方。
    @DefaultEmptyString var narrativeSyncProviderID: String

    enum AIFlavorRulesDefault: DefaultValueProvider {
        static let defaultValue = AppSettings.defaultAIFlavorRules
    }

    enum ReasoningPolicyDefault: DefaultValueProvider {
        static let defaultValue: ReasoningContextPolicy = .none
    }

    enum SkillsDefault: DefaultValueProvider {
        static var defaultValue: [Skill] { PromptLibrary.defaultSkills }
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
        corpusEnabled: Bool = false,
        streamByDefault: Bool = true,
        universeEntries: [UniverseEntry] = [],
        enabledUniverseEntryIDs: [String] = [],
        theme: AppTheme = .system,
        lightPaperTheme: LightPaperTheme = .oatPaper,
        bodyFontSize: Double = 17,
        contextWindowTokens: Int = 0,
        inputBudgetTokens: Int = AppSettings.defaultInputBudgetTokens,
        reservedOutputTokens: Int = AppSettings.defaultReservedOutputTokens,
        limitAnimationFrameRate: Bool = false,
        hapticsEnabled: Bool = true,
        narrativeSyncProviderID: String = "",
        globalPreset: String = "",
        aiFlavorRules: String = AppSettings.defaultAIFlavorRules,
        skills: [Skill]? = nil,
        corpusLibraries: [CorpusLibrary] = [],
        reinforceStyleAtTail: Bool = true,
        sleepTimeStateSync: Bool = true,
        autoSceneContextPruning: Bool = true,
        reasoningContextPolicy: ReasoningContextPolicy = .none,
        enableWriterReadOnlyTools: Bool = false
    ) {
        let defaults = providers ?? ProviderKind.allCases.map { ProviderSetting(kind: $0) }
        self.providers = defaults
        self.activeProviderID = activeProviderID.isEmpty
            ? (defaults.first?.id ?? "")
            : activeProviderID
        self.corpusEnabled = corpusEnabled
        self.streamByDefault = streamByDefault
        self.universeEntries = universeEntries
        self.enabledUniverseEntryIDs = enabledUniverseEntryIDs
        self.theme = theme
        self.lightPaperTheme = lightPaperTheme
        self.bodyFontSize = bodyFontSize
        self.contextWindowTokens = contextWindowTokens
        self.inputBudgetTokens = inputBudgetTokens
        self.reservedOutputTokens = reservedOutputTokens
        self.limitAnimationFrameRate = limitAnimationFrameRate
        self.hapticsEnabled = hapticsEnabled
        self.narrativeSyncProviderID = narrativeSyncProviderID
        self.globalPreset = globalPreset
        self.aiFlavorRules = aiFlavorRules
        self.skills = skills ?? PromptLibrary.defaultSkills
        self.corpusLibraries = corpusLibraries
        self.reinforceStyleAtTail = reinforceStyleAtTail
        self.sleepTimeStateSync = sleepTimeStateSync
        self.autoSceneContextPruning = autoSceneContextPruning
        self.reasoningContextPolicy = reasoningContextPolicy
        self.enableWriterReadOnlyTools = enableWriterReadOnlyTools
    }

    /// 提示词可用预算：上下文窗口 − 预留输出，再保留一成余量。
    ///
    /// 供 `TokenEstimator.trimTail(_:toTokens:)` 使用，下限 1024 以防窗口或预留填反导致负值。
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

    /// 本书实际注入的宇宙条目：全局启用与本书勾选，两者缺一不可。
    func enabledUniverseEntries(for projectEntryIDs: [String]) -> [UniverseEntry] {
        let selected = Set(projectEntryIDs)
        return universeEntries.filter { $0.enabled && selected.contains($0.id) }
    }

    var narrativePromptConfig: NarrativePromptConfig {
        let provider = activeProvider
        let supportsTools = NarrativeReadTools.supportsNativeTools(provider: provider)
        let usesResponses = provider?.kind == .openAICompatible
            && provider?.effectiveWireProtocol == .responses
        return NarrativePromptConfig(
            globalPreset: globalPreset,
            aiFlavorRules: aiFlavorRules,
            skills: skills,
            corpusEnabled: corpusEnabled,
            corpusLibraries: corpusLibraries,
            universeEntries: universeEntries,
            reinforceStyleAtTail: reinforceStyleAtTail,
            reasoningContextPolicy: reasoningContextPolicy,
            enableWriterReadOnlyTools: enableWriterReadOnlyTools,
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
