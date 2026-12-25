// 提示词块模型：分类、块与装配结果。

import Foundation

// MARK: - 块模型

/// 提示词块分类。
///
/// 分类决定块落在哪一侧：智能体指令 / 全局预设 / 技能是 system 侧固定提示词；
/// 对话历史是真正的历史 messages；正文是随请求附带的只读数据块。
enum PromptCategory: String {
    case preset = "全局预设"
    case agentPrompt = "智能体指令"
    case chatHistory = "对话历史"
    case authoritativeBody = "正文"
    case skill = "技能"
}

struct PromptBlock {
    var key: String
    var category: PromptCategory
    var title: String
    var body: String
    var locked: Bool = false
    /// 正文自带 `# <名称>` 标题，渲染时不再补一行 `# <标题>`。
    var hasOwnHeading: Bool = false

    /// 块的渲染形态：`# <标题>` 与换行与正文。
    ///
    /// 标题行用 `# ` 前缀，使技能等块的正文本身保持
    /// `# <名称>\n<内容>`，块标题沿用的是同一套 Markdown 写法。
    var rendered: String {
        if body.isEmpty { return "" }
        if hasOwnHeading || title.isEmpty { return body }
        return "# " + title + "\n" + body
    }
}

/// 提示词块预览与装配输入。
struct PromptAssembly {
    struct Skill {
        var id: String
        var name: String
        var content: String
    }

    /// 当前书稿的项目 ID。
    var projectID: String = ""
    /// 全局预设正文即用户填写原文，不加前后缀。
    var globalPreset: String = ""
    /// 启用的技能。
    var skills: [Skill] = []
    /// 去 AI 味规则；块标题为「全局审查规则」。
    var aiFlavorRules: String = ""
    /// 当前书稿正文。
    var body: String = ""
    /// 正文块标题里的 `<范围>` 标签。
    var bodyRange: PromptLibrary.BodyRange = .full

    /// 这次真正进了提示词的块键，供「提示词回看」展示来源。
    var sourceIds: [String] {
        var ids: [String] = []
        if !globalPreset.isEmpty { ids.append("preset:global") }
        ids.append(contentsOf: skills.map { "skill:\($0.id)" })
        if !aiFlavorRules.isEmpty { ids.append("rules:ai-flavor") }
        if !body.isEmpty { ids.append("body:authoritative") }
        return ids
    }
}
