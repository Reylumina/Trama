import Foundation
import CoreTextKit
import CoreNarrativeKit

/// 提示词集成管理器里的「技能」条目。
///
/// 技能是跨项目复用的指令模板：启用后按 `# <技能名>\n<内容>` 封装为技能块，
/// 位于「全局预设」之后、「去 AI 味规则」之前。
struct Skill: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var content: String
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        name: String,
        content: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.content = content
        self.enabled = enabled
    }

    /// 技能块：`# <技能名>\n<内容>`。没启用或没名字 → 不生成块。
    var promptBlock: String? {
        guard enabled,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return PromptTemplate.render(PromptLibrary.skillBlockTemplate, [
            "技能名": name,
            "技能内容": renderedContent(hasGlobalPreset: false),
        ])
    }

    /// 技能实际注入正文：内置自由写作规范与全局预设冲突时，改用要求以全局预设为准的固定正文。
    func renderedContent(hasGlobalPreset: Bool) -> String {
        guard hasGlobalPreset,
              id == Skill.builtinFreeWritingAgent.id,
              content == PromptLibrary.freeWritingAgentBase
        else {
            return content
        }
        return PromptLibrary.freeWritingAgentBaseWithGlobalPreset
    }

    /// 自由写作 Agent 基础规范：默认技能，也是没有自定义技能时的默认规范。
    static var builtinFreeWritingAgent: Skill {
        Skill(
            id: "builtin-free-writing-agent",
            name: "自由写作 Agent 基础规范",
            content: PromptLibrary.freeWritingAgentBase,
            enabled: true
        )
    }

    /// 新建设置时的默认技能列表。
    static var defaults: [Skill] {
        [builtinFreeWritingAgent]
    }
}

/// 提示词集成管理器负责的三类可编辑指令。
///
/// 装配顺序：全局预设 → 技能 → 去 AI 味规则。
/// 预览与实际发送共用 `PromptComposer.tierZeroBlocks`，保证静态前缀逐字一致。
enum PromptIntegration {
    static func blocks(
        globalPreset: String,
        skills: [Skill],
        aiFlavorRules: String,
        universes: [UniverseEntry] = [],
        imitationTemplate: String = "",
        alwaysOnLorePages: [EntityPage] = []
    ) -> [PromptBlock] {
        PromptComposer.tierZeroBlocks(
            globalPreset: globalPreset,
            skills: skills,
            aiFlavorRules: aiFlavorRules,
            universes: universes,
            imitationTemplate: imitationTemplate,
            alwaysOnLorePages: alwaysOnLorePages
        )
    }
}
