import Foundation

/// 全局设置。落盘到 `Application Support/Trama/settings.json`。
struct AppSettings: Codable {
    var providers: [ProviderSetting]
    var activeProviderID: String
    /// 语料收集库开关：控制写作上下文是否注入语料文风范例。
    var corpusEnabled: Bool
    /// 关闭流式时走一次性请求。
    var streamByDefault: Bool
    /// 宇宙层：跨项目共享的设定。
    var universeEntries: [UniverseEntry]
    /// 当前书项目启用的宇宙条目集合（单项目配置保存在 ProjectPayload 中，
    /// 此处存储全局启用的默认集合）。
    var enabledUniverseEntryIDs: [String]

    // MARK: 提示词集成管理器

    /// 全局预设。正文原样注入，不加任何前后缀。
    var globalPreset: String
    /// 去 AI 味规则。渲染成「用户确认的写作偏好：\n<内容>」。
    var aiFlavorRules: String
    /// 出厂默认去 AI 味规则。
    static let defaultAIFlavorRules: String = """
    去AI味约束
    1. 对话：控制对白比例，非正面交锋以动作、神态与叙述推进为主；避免连续三轮以上无动作承托的一问一答，不借人物台词硬塞背景，能以画面和细节传达的信息不必说破。
    2. 语感：避免“我的意思是”“哦，得了吧”等翻译腔表达；减少被动句、冗长定语与连续“的/地”修饰，优先以连贯动词与自然汉语语序推进。
    3. 数字与量词：除必要设定与账目外，避免“两秒”“半寸”等机械精确刻度，亦勿反复堆砌“片刻、半晌、微微、两下、几步”等陈旧模糊词，以具体动作与环境变化交代时间与距离。
    4. 断句：避免“没停、没躲”“不退、不避”“快、准、狠”等刻意堆砌紧张感的破碎短句，使句长随场景节奏自然变化，保持行文连贯。
    5. 心理：避免“他感到一阵复杂的情绪”“空气仿佛凝固了”等抽离画面的总结式旁白，以具体举动、感官细节与即时反应呈现内心变化。
    """
    /// 是否在提示词末尾注入「尾段风格锚定」，强化全局预设与文风约束。
    var reinforceStyleAtTail: Bool
    /// 采纳正文后是否在后台静默运行 Sleep-Time 状态与伏笔同步子 Agent。
    var sleepTimeStateSync: Bool
    /// 后台检测到换场或叙事层切换时，自动收起前场正文与旧气泡（保留本地历史并可一键还原）。
    var autoSceneContextPruning: Bool
    /// 历史思维链回灌策略。
    var reasoningContextPolicy: ReasoningContextPolicy
    /// 是否允许写作时调用只读查前文工具（实验项；默认关闭，由本地 BM25F 预检直出）。
    var enableWriterReadOnlyTools: Bool
    /// 技能列表。启用的每条渲染成 `# <技能名>\n<内容>`。
    var skills: [Skill]
    /// 语料收集库列表（平铺多库结构）。
    var corpusLibraries: [CorpusLibrary]

    // MARK: 外观

    /// 主题。设置页用 `.preferredColorScheme` 立刻生效。
    var theme: AppTheme
    /// 浅色纸感杂志主题（同时联动暗黑策展深色态的暖墨与印章强调色）。
    var lightPaperTheme: LightPaperTheme
    /// 正文字号（pt）。写作台、阅读页渲染正文时读它；设置页负责写入和预览。
    var bodyFontSize: Double

    // MARK: 长上下文预算

    /// 长上下文预算的出厂值；存档合并与备份摘要据此判断是否被改过。
    static let defaultInputBudgetTokens = 32_768
    static let defaultReservedOutputTokens = 30_000

    /// 上下文窗口大小（token）。默认按 `TokenEstimator.contextWindow(for:)` 的
    /// 估计值；用户改过就以这里的值为准。
    var contextWindowTokens: Int
    /// 输入预算（token），出厂 32768。
    var inputBudgetTokens: Int
    /// 给输出预留的 token。预算 = 窗口 − 预留 − 安全余量。
    var reservedOutputTokens: Int

    // MARK: 界面

    /// 把界面动画限制到 60 帧（省电、降发热）。
    var limitAnimationFrameRate: Bool
    /// 触感反馈。
    var hapticsEnabled: Bool

    // MARK: 用量

    /// 累计 token 消耗（估算）。
    var tokenUsageTotal: Int
    /// 「世界更新模型」：为自动世界更新与档案提取单独指定供应方，留空则复用当前供应方。
    var narrativeSyncProviderID: String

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
        tokenUsageTotal: Int = 0,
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
        self.tokenUsageTotal = tokenUsageTotal
        self.narrativeSyncProviderID = narrativeSyncProviderID
        self.globalPreset = globalPreset
        self.aiFlavorRules = aiFlavorRules
        self.skills = skills ?? Skill.defaults
        self.corpusLibraries = corpusLibraries
        self.reinforceStyleAtTail = reinforceStyleAtTail
        self.sleepTimeStateSync = sleepTimeStateSync
        self.autoSceneContextPruning = autoSceneContextPruning
        self.reasoningContextPolicy = reasoningContextPolicy
        self.enableWriterReadOnlyTools = enableWriterReadOnlyTools
    }

    /// 提示词能用的预算：上下文窗口 − 预留输出，再留一成安全空间。
    ///
    /// `TokenEstimator.trimTail(_:toTokens:)` 直接吃这个值；下限 1024 防止把
    /// 窗口/预留填反了以后算出负数。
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

    private enum CodingKeys: String, CodingKey {
        case providers, activeProviderID, corpusEnabled, streamByDefault
        case universeEntries, enabledUniverseEntryIDs
        case globalPreset, aiFlavorRules, reinforceStyleAtTail, sleepTimeStateSync
        case autoSceneContextPruning, reasoningContextPolicy, enableWriterReadOnlyTools
        case skills, corpusLibraries
        case theme, lightPaperTheme, bodyFontSize
        case contextWindowTokens, inputBudgetTokens, reservedOutputTokens
        case limitAnimationFrameRate, hapticsEnabled, tokenUsageTotal
        case narrativeSyncProviderID
    }

    /// 支持外部/局部设置备份（与 `Archive.FullBackupPayload.settingsKeyNames` 及
    /// `Archive.mergeSettings` 配套）：缺键回填当前出厂默认值，字段类型错误仍抛错。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 外部备份缺少 `providers` 时解成空数组，由 `Archive.mergeSettings` 保留本机列表，
        // 避免生成新 UUID 导致 Keychain 中已存 API Key 失配。
        providers = try c.decodeIfPresent([ProviderSetting].self, forKey: .providers) ?? []
        activeProviderID = try c.decodeIfPresent(String.self, forKey: .activeProviderID) ?? ""
        corpusEnabled = try c.decodeIfPresent(Bool.self, forKey: .corpusEnabled) ?? false
        streamByDefault = try c.decodeIfPresent(Bool.self, forKey: .streamByDefault) ?? true
        universeEntries = try c.decodeIfPresent([UniverseEntry].self, forKey: .universeEntries) ?? []
        enabledUniverseEntryIDs =
            try c.decodeIfPresent([String].self, forKey: .enabledUniverseEntryIDs) ?? []
        globalPreset = try c.decodeIfPresent(String.self, forKey: .globalPreset) ?? ""
        aiFlavorRules =
            try c.decodeIfPresent(String.self, forKey: .aiFlavorRules)
            ?? AppSettings.defaultAIFlavorRules
        reinforceStyleAtTail =
            try c.decodeIfPresent(Bool.self, forKey: .reinforceStyleAtTail) ?? true
        sleepTimeStateSync =
            try c.decodeIfPresent(Bool.self, forKey: .sleepTimeStateSync) ?? true
        autoSceneContextPruning =
            try c.decodeIfPresent(Bool.self, forKey: .autoSceneContextPruning) ?? true
        reasoningContextPolicy =
            try c.decodeIfPresent(ReasoningContextPolicy.self, forKey: .reasoningContextPolicy)
            ?? .none
        enableWriterReadOnlyTools =
            try c.decodeIfPresent(Bool.self, forKey: .enableWriterReadOnlyTools) ?? false
        skills = try c.decodeIfPresent([Skill].self, forKey: .skills) ?? Skill.defaults
        corpusLibraries =
            try c.decodeIfPresent([CorpusLibrary].self, forKey: .corpusLibraries) ?? []
        theme = try c.decodeIfPresent(AppTheme.self, forKey: .theme) ?? .system
        lightPaperTheme =
            try c.decodeIfPresent(LightPaperTheme.self, forKey: .lightPaperTheme) ?? .oatPaper
        bodyFontSize = try c.decodeIfPresent(Double.self, forKey: .bodyFontSize) ?? 17
        contextWindowTokens = try c.decodeIfPresent(Int.self, forKey: .contextWindowTokens) ?? 0
        inputBudgetTokens =
            try c.decodeIfPresent(Int.self, forKey: .inputBudgetTokens)
            ?? AppSettings.defaultInputBudgetTokens
        reservedOutputTokens =
            try c.decodeIfPresent(Int.self, forKey: .reservedOutputTokens)
            ?? AppSettings.defaultReservedOutputTokens
        limitAnimationFrameRate =
            try c.decodeIfPresent(Bool.self, forKey: .limitAnimationFrameRate) ?? false
        hapticsEnabled = try c.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? true
        tokenUsageTotal = try c.decodeIfPresent(Int.self, forKey: .tokenUsageTotal) ?? 0
        narrativeSyncProviderID =
            try c.decodeIfPresent(String.self, forKey: .narrativeSyncProviderID) ?? ""
        if activeProviderID.isEmpty, let first = providers.first {
            activeProviderID = first.id
        }
    }

}
