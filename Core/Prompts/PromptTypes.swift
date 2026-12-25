// 提示词块模型：分类、块与装配结果。

import Foundation

// MARK: - 块模型

/// 提示词块的 6 个分类。
///
/// 分类决定块落在哪一侧：智能体指令 / 全局预设 / 技能是 system 侧固定提示词；
/// 对话历史是真正的历史 messages；世界资料 / 正文是随请求附带的只读数据块。
enum PromptCategory: String {
    case preset = "全局预设"
    case agentPrompt = "智能体指令"
    case chatHistory = "对话历史"
    case authoritativeBody = "正文"
    case worldbook = "世界资料"
    case skill = "技能"
}

/// 单条提示词块，包含唯一键、分类、标题、正文与锁定标记。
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
    /// 标题行用 `# ` 前缀，是因为技能与世界资料类块的正文本身就是
    /// `# <名称>\n<内容>`，块标题沿用的是同一套 Markdown 写法。
    var rendered: String {
        if body.isEmpty { return "" }
        if hasOwnHeading || title.isEmpty { return body }
        return "# " + title + "\n" + body
    }
}

/// 提示词块预览与装配输入，空字段对应的块不会生成。
struct PromptAssembly {
    struct Skill {
        var id: String
        var name: String
        var content: String
    }

    struct Universe {
        var id: String
        var name: String
        var content: String
    }

    struct Corpus {
        var libraryID: String
        var libraryName: String
        var entryID: String
        var entryName: String
        var category: String
        var text: String
    }

    struct Worldbook {
        var id: String
        var name: String
        var content: String
    }

    /// 第 1 块：全局预设，正文即用户填写原文，不加前后缀。
    var globalPreset: String = ""
    /// 第 2 块：启用的技能。
    var skills: [Skill] = []
    /// 第 3 块：去 AI 味规则。标题叫「全局审查规则」。
    var aiFlavorRules: String = ""
    /// 第 4 块：宇宙共享世界书。
    var universes: [Universe] = []
    /// 第 5 块：本书仿写模板。
    var imitationTemplate: String = ""
    /// 第 6 块：剧情梗概。
    var plotOutline: String = ""
    /// 第 7 块：语料条目。
    var corpus: [Corpus] = []
    /// 第 8 块：项目世界书词条。
    var worldbooks: [Worldbook] = []
    /// 第 9 块：正文。
    var body: String = ""
    /// 第 9 块标题里的 `<范围>`（三种取值）。
    var bodyRange: PromptLibrary.BodyRange = .full

    /// 这次真正进了提示词的块键，供「提示词回看」展示来源。
    var sourceIds: [String] {
        var ids: [String] = []
        if !globalPreset.isEmpty { ids.append("preset:global") }
        ids.append(contentsOf: skills.map { "skill:\($0.id)" })
        if !aiFlavorRules.isEmpty { ids.append("rules:ai-flavor") }
        ids.append(contentsOf: universes.map { "universe:\($0.id)" })
        if !imitationTemplate.isEmpty { ids.append("world:imitation-template") }
        if !plotOutline.isEmpty { ids.append("world:plot-outline") }
        ids.append(contentsOf: corpus.map { "corpus:\($0.libraryID):\($0.entryID)" })
        ids.append(contentsOf: worldbooks.map { "worldbook:\($0.id)" })
        if !body.isEmpty { ids.append("body:authoritative") }
        return ids
    }
}
