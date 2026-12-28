import CoreContextKit
import CoreTextKit
import Foundation

/// Muse 提示词模板与辅助格式化函数。
public enum MusePromptLibrary {

    // MARK: - 写作与上下文块模板

    /// Agent自由写作基础规范（默认技能）。
    public static let freeWritingAgentBase = """
    适用于各类写作、续写、润色、重写及相关讨论。
    准确理解用户意图。生成内容仅作为对话候选稿，是否写入、编辑或追加到正文，由用户决定。
    回顾前文时，可调用只读工具精读已写正文，范围仅限续写锚点之前。
    依据现有资料作答，缺失信息如实说明。讨论问题时直接回答，收到写作要求再输出正文。
    清晰区分确切事实与待确认的推测。回复紧扣当下需求，直接呈现结果。
    """

    public static let skillBlockTemplate = """
    # {{技能名}}
    {{技能内容}}
    """

    public static let stylePreferenceTemplate = """
    用户确认的写作偏好：
    {{aiFlavorRules}}
    """

    public static let authoritativeBodyTemplate = """
    【当前书稿正文｜{{范围}}】
    这是本书当前唯一有效的正文版本。续写任务直接承接正文末句之后的新内容，保持衔接自然、情节连贯；已有内容直接跳过。
    若当前指令要求分析、建议等非正文任务，直接按指令完成。
    【正文开始】
    {{正文}}
    【正文结束｜以上均为已存在正文，续写从最后一个可见字符之后开始】
    """

    public static let continuationAnchorTemplate = """
    【指定续写锚点｜已有回复末尾，仅用于定位，不代表已写入正文】
    {{锚点文本}}
    【锚点结束｜只从该处之后生成新内容】
    """

    // MARK: - 续写与改写指令

    public static let continueLatestBubbleInstruction = "继续当前最新气泡：优先从本轮提供的「指定续写锚点」末尾之后接续；无指定锚点时，从「当前书稿正文」末尾之后接续。直接输出新增内容，保持情节、人物与语气连贯。"

    public static let continueLastFragmentInstruction = "上一条助手消息是同一条回复已生成的末尾片段。请直接承接该片段最后一个字符之后的新内容，保持上下文、语气与格式连续。"

    public static let rewriteBaseInstruction = "仅改写【待改写片段】，完整保留未要求改动的人物事实、视角、时态与上下文衔接。仅输出改写后的纯文本片段本身，省去引号、Markdown 标记、前后文与解释文字。"

    // MARK: - 模板渲染

    public static func render(_ template: String, _ values: [String: String]) -> String {
        PromptTemplate.render(template, values)
    }
}

/// Muse 提示词装配配置快照，解耦宿主 `AppSettings`。
public struct MusePromptConfig: Sendable {
    public static let defaultAIFlavorRules: String = """
    对话：控制对白比例。非正面交锋以动作、神态及叙述推进。连续三轮以上的对话须穿插动作。背景信息融入细节与画面，以具象内容留白。
    语感：采用自然汉语语序。多用主动句和连贯动词，精简定语及“的/地”修饰。台词契合语境，表述自然准确。
    时间与空间：除设定与账目外，以动作进程、光影及环境变化交代时间与距离，量词与程度词兼顾自然度与丰富度。
    断句：句长随场景节奏起伏调整，保持叙述连贯与呼吸感，避免刻意营造紧张感。
    """

    public var globalPreset: String
    public var aiFlavorRules: String
    public var skills: [Skill]
    public var reinforceStyleAtTail: Bool
    public var reasoningContextPolicy: ReasoningContextPolicy
    public var enableRecallTools: Bool
    public var providerSupportsTools: Bool
    public var usesResponsesAPI: Bool

    public init(
        globalPreset: String = "",
        aiFlavorRules: String = MusePromptConfig.defaultAIFlavorRules,
        skills: [Skill]? = nil,
        reinforceStyleAtTail: Bool = true,
        reasoningContextPolicy: ReasoningContextPolicy = .none,
        enableRecallTools: Bool = true,
        providerSupportsTools: Bool = false,
        usesResponsesAPI: Bool = false
    ) {
        self.globalPreset = globalPreset
        self.aiFlavorRules = aiFlavorRules
        self.skills = skills ?? Skill.defaults
        self.reinforceStyleAtTail = reinforceStyleAtTail
        self.reasoningContextPolicy = reasoningContextPolicy
        self.enableRecallTools = enableRecallTools
        self.providerSupportsTools = providerSupportsTools
        self.usesResponsesAPI = usesResponsesAPI
    }
}

public extension Skill {
    /// `# <技能名>\n<内容>`；未启用或名称为空时不生成块。
    var promptBlock: String? {
        guard enabled,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return MusePromptLibrary.render(MusePromptLibrary.skillBlockTemplate, [
            "技能名": name,
            "技能内容": content,
        ])
    }

    /// Agent自由写作基础规范：默认技能，也是没有自定义技能时的默认规范。
    static var builtinFreeWritingAgent: Skill {
        Skill(
            id: "builtin-free-writing-agent",
            name: "Agent自由写作基础规范",
            content: MusePromptLibrary.freeWritingAgentBase,
            enabled: true
        )
    }

    /// 新建设置时的默认技能列表。
    static var defaults: [Skill] {
        [builtinFreeWritingAgent]
    }
}

/// 将全局预设、技能、去 AI 味规则与正文按稳定顺序组装为块。
///
/// 静态块顺序固定，便于服务端复用 KV Prefix Cache。
public enum MusePromptComposer {
    public static func tierZeroBlocks(
        globalPreset: String,
        skills: [Skill],
        aiFlavorRules: String
    ) -> [PromptBlock] {
        let enabledSkills = skills.filter {
            $0.enabled && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return writingBlocks(
            globalPreset: globalPreset,
            skills: enabledSkills,
            aiFlavorRules: aiFlavorRules
        )
    }

    /// 静态块顺序：全局预设 → 技能 → 去 AI 味规则 → 正文。
    public static func writingBlocks(
        globalPreset: String = "",
        skills: [Skill] = [],
        aiFlavorRules: String = "",
        body: String = "",
        bodyRange: PromptBodyRange = .full
    ) -> [PromptBlock] {
        var blocks: [PromptBlock] = []

        if !globalPreset.isEmpty {
            blocks.append(PromptBlock(
                key: "preset:global",
                category: .preset,
                title: "全局预设",
                body: globalPreset,
                hasOwnHeading: true
            ))
        }

        for skill in skills {
            blocks.append(PromptBlock(
                key: "skill:" + skill.id,
                category: .skill,
                title: "技能：" + skill.name,
                body: MusePromptLibrary.render(MusePromptLibrary.skillBlockTemplate, [
                    "技能名": skill.name,
                    "技能内容": skill.content,
                ]),
                hasOwnHeading: true
            ))
        }

        if !aiFlavorRules.isEmpty {
            blocks.append(PromptBlock(
                key: "preference:style",
                category: .skill,
                title: "全局审查规则",
                body: MusePromptLibrary.render(MusePromptLibrary.stylePreferenceTemplate, [
                    "aiFlavorRules": aiFlavorRules,
                ])
            ))
        }

        if !body.isEmpty {
            blocks.append(PromptBlock(
                key: "body:authoritative",
                category: .authoritativeBody,
                title: "本书正文（" + bodyRange.label + "）",
                body: MusePromptLibrary.render(MusePromptLibrary.authoritativeBodyTemplate, [
                    "范围": bodyRange.label,
                    "正文": body,
                ])
            ))
        }

        return blocks
    }
}
