// 提示词块模型：装配结果（共享分类与块模型见 Shared/Core/Prompts/PromptPrimitives.swift）。

import CoreNarrativeKit
import Foundation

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
        var registerProfile: StyleDistiller.RegisterProfile? = nil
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
    /// 第 3 块：去 AI 味规则，标题为「全局审查规则」。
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
        PromptComposer.writingBlocks(self).map(\.key)
    }
}
