import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 将全局预设、技能、去 AI 味规则与正文按稳定顺序组装为块。
///
/// 静态块顺序固定，便于服务端复用 KV Prefix Cache。
enum PromptComposer {

    // MARK: - 主写作请求的块顺序

    static func tierZeroBlocks(
        globalPreset: String,
        skills: [Skill],
        aiFlavorRules: String
    ) -> [PromptBlock] {
        var assembly = PromptAssembly()
        assembly.globalPreset = globalPreset
        assembly.skills = skills
            .filter { $0.enabled && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { PromptAssembly.Skill(id: $0.id, name: $0.name, content: $0.content) }
        assembly.aiFlavorRules = aiFlavorRules
        return writingBlocks(assembly)
    }

    /// 静态块顺序：全局预设 → 技能 → 去 AI 味规则 → 正文。
    static func writingBlocks(_ assembly: PromptAssembly) -> [PromptBlock] {
        var blocks: [PromptBlock] = []

        if !assembly.globalPreset.isEmpty {
            blocks.append(PromptBlock(
                key: "preset:global",
                category: .preset,
                title: "全局预设",
                body: assembly.globalPreset,
                hasOwnHeading: true
            ))
        }

        for skill in assembly.skills {
            blocks.append(PromptBlock(
                key: "skill:" + skill.id,
                category: .skill,
                title: "技能：" + skill.name,
                body: PromptLibrary.render(PromptLibrary.skillBlockTemplate, [
                    "技能名": skill.name,
                    "技能内容": skill.content,
                ]),
                hasOwnHeading: true
            ))
        }

        if !assembly.aiFlavorRules.isEmpty {
            blocks.append(PromptBlock(
                key: "preference:style",
                category: .skill,
                title: "全局审查规则",
                body: PromptLibrary.render(PromptLibrary.stylePreferenceTemplate, [
                    "aiFlavorRules": assembly.aiFlavorRules,
                ])
            ))
        }

        if !assembly.body.isEmpty {
            blocks.append(PromptBlock(
                key: "body:authoritative",
                category: .authoritativeBody,
                title: "本书正文（" + assembly.bodyRange.label + "）",
                body: PromptLibrary.render(PromptLibrary.authoritativeBodyTemplate, [
                    "范围": assembly.bodyRange.label,
                    "正文": assembly.body,
                ])
            ))
        }

        return blocks
    }

    // MARK: - 工具

    /// 获取末尾 `limit` 个 Unicode 码点。
    static func codePointTail(_ text: String, limit: Int) -> String {
        UTF16Boundary.codePointTail(text, limit: limit)
    }

    /// 块键使用的 12 位稳定短哈希。
    static func shortHash(_ text: String) -> String {
        PromptPrimitives.shortHash(text)
    }

    // MARK: - 历史消息

    /// `ChatMessage` → `LLMMessage`：空内容丢弃，角色直映射，并按策略附带思维链。
    static func llmMessages(
        from messages: [ChatMessage],
        reasoningPolicy: ReasoningContextPolicy = .all
    ) -> [LLMMessage] {
        PromptPrimitives.llmMessages(from: messages, reasoningPolicy: reasoningPolicy)
    }
}


