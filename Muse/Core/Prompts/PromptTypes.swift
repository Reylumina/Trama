// 提示词块模型：装配结果（共享分类与块模型见 Shared/Core/Prompts/PromptPrimitives.swift）。

import Foundation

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
        if !aiFlavorRules.isEmpty { ids.append("preference:style") }
        if !body.isEmpty { ids.append("body:authoritative") }
        return ids
    }
}
