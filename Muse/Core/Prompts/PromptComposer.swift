import CoreContextKit
import CoreModelKit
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
        let scalars = Array(text.unicodeScalars)
        let drop = max(0, scalars.count - limit)
        guard drop > 0 else { return text }
        var result = ""
        result.unicodeScalars.append(contentsOf: scalars[drop...])
        return result
    }

    /// 块键使用的 12 位稳定短哈希（FNV-1a 64 位截取，仅用于块唯一标识，不进入提示词文本）。
    static func shortHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(String(hash, radix: 16).prefix(12))
    }

    // MARK: - 历史消息

    /// `ChatMessage` → `LLMMessage`：空内容丢弃，角色直映射，并按策略附带思维链。
    /// 写请求组装与上下文占用估算共用这一份规则。
    static func llmMessages(
        from messages: [ChatMessage],
        reasoningPolicy: ReasoningContextPolicy = .all
    ) -> [LLMMessage] {
        var assistantIndices: [Int] = []
        for (idx, msg) in messages.enumerated()
        where msg.role == .assistant && msg.contextMode == .normal {
            if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                assistantIndices.append(idx)
            }
        }
        let keptReasoningIndices: Set<Int>
        switch reasoningPolicy {
        case .none:
            keptReasoningIndices = []
        case .recentTwo:
            // 按固定步长（4 轮）成批淘汰早期思维链，避免每轮就地修改 N-2 历史消息破坏 DeepSeek/Kimi/GLM KV 前缀缓存。
            let stride = 4
            let cutoff = (max(0, assistantIndices.count - 2) / stride) * stride
            keptReasoningIndices = Set(assistantIndices[cutoff...])
        case .all:
            keptReasoningIndices = Set(assistantIndices)
        }

        return messages.enumerated().compactMap { index, message -> LLMMessage? in
            let outgoingContent: String
            let outgoingReasoning: String?
            switch message.contextMode {
            case .excluded:
                return nil
            case .summaryOnly:
                let summary = message.prunedSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !summary.isEmpty else { return nil }
                outgoingContent = "[前情摘要：\(summary)]"
                outgoingReasoning = nil
            case .normal:
                let content = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { return nil }
                outgoingContent = content
                outgoingReasoning = keptReasoningIndices.contains(index) ? message.reasoning : nil
            }

            switch message.role {
            case .user:
                return LLMMessage.user(outgoingContent)
            case .assistant:
                return LLMMessage.assistant(outgoingContent, reasoningContent: outgoingReasoning)
            case .system:
                return LLMMessage.system(outgoingContent)
            }
        }
    }
}


