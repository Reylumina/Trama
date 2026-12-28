import CoreModelKit
import CoreTextKit
import Foundation

/// 提示词块分类：决定块落在 system 指令侧、历史消息侧还是只读数据侧。
public enum PromptCategory: String, Sendable {
    case preset = "全局预设"
    case agentPrompt = "智能体指令"
    case chatHistory = "对话历史"
    case authoritativeBody = "正文"
    case worldbook = "世界资料"
    case skill = "技能"
}

/// 单条提示词块，包含唯一键、分类、标题、正文与锁定标记。
public struct PromptBlock: Sendable {
    public var key: String
    public var category: PromptCategory
    public var title: String
    public var body: String
    public var locked: Bool
    /// 正文自带 `# <名称>` 标题，渲染时直接输出正文。
    public var hasOwnHeading: Bool

    public init(
        key: String,
        category: PromptCategory,
        title: String,
        body: String,
        locked: Bool = false,
        hasOwnHeading: Bool = false
    ) {
        self.key = key
        self.category = category
        self.title = title
        self.body = body
        self.locked = locked
        self.hasOwnHeading = hasOwnHeading
    }

    /// 块的渲染形态：`# <标题>` 与换行与正文。
    public var rendered: String {
        if body.isEmpty { return "" }
        if hasOwnHeading || title.isEmpty { return body }
        return "# " + title + "\n" + body
    }
}

/// 正文块标题里的 `<范围>` 标签。
public enum PromptBodyRange: Equatable, Sendable {
    case anchorPrefix(count: Int)
    case full
    case tail(count: Int)

    public var label: String {
        switch self {
        case .anchorPrefix(let count): return "锚点前 " + String(count) + " 字"
        case .full: return "全文"
        case .tail(let count): return "末尾 " + String(count) + " 字"
        }
    }
}

/// 提示词集成中的「技能」条目。
///
/// 技能是跨项目复用的指令模板：启用后按 `# <技能名>\n<内容>` 封装为技能块，
/// 位于「全局预设」之后、「去 AI 味规则」之前。
public struct Skill: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var content: String
    public var enabled: Bool

    public init(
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
}

/// 双端共用的提示词组装辅助：稳定短哈希、对话消息映射、连续角色合并与选区改写正文切片。
public enum PromptPrimitives {
    /// 块键使用的 12 位稳定短哈希（取 SHA-256 前 12 位十六进制）。
    public static func shortHash(_ text: String) -> String {
        String(ContentHash.of(text).prefix(12))
    }

    /// `ChatMessage` → `LLMMessage`：空内容丢弃，角色直映射，并按策略附带思维链。
    public static func llmMessages(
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
            // 按固定步长（4 轮）成批淘汰早期思维链，避免每轮就地修改 N-2 历史消息破坏 KV 前缀缓存。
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

    /// 合并连续同角色非 system 消息，保留工具调用配对边界。
    public static func mergeConsecutiveNonSystemRoles(_ messages: [LLMMessage]) -> [LLMMessage] {
        var result: [LLMMessage] = []
        for msg in messages {
            if msg.role != .system,
               var last = result.last,
               last.role == msg.role,
               msg.toolCalls == nil,
               last.toolCalls == nil {
                if last.content.isEmpty {
                    last.content = msg.content
                } else if !msg.content.isEmpty {
                    last.content += "\n\n" + msg.content
                }
                result[result.count - 1] = last
            } else {
                result.append(msg)
            }
        }
        return result
    }

    /// 构建选区改写的前后文衔接切片与标准 user 消息体。
    public static func rewriteContext(
        manuscript: String,
        range: NSRange
    ) -> (before: String, after: String) {
        let nsManuscript = manuscript as NSString
        let safeStart = UTF16Boundary.alignComposedBackward(range.location, in: nsManuscript)
        let rawEnd = safeStart + min(nsManuscript.length - safeStart, max(0, range.length))
        let safeEnd = UTF16Boundary.alignComposedBackward(rawEnd, in: nsManuscript)
        let beforeContext = UTF16Boundary.codePointTail(nsManuscript.substring(to: safeStart), limit: 500)
        let afterContext = String(nsManuscript.substring(from: safeEnd).prefix(300))
        return (beforeContext, afterContext)
    }

    public static func rewriteUserMessage(
        beforeContext: String,
        selection: String,
        afterContext: String,
        instruction: String,
        leadingSections: [String] = []
    ) -> String {
        var userSections = leadingSections
        if !beforeContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【上文衔接（仅作定位参考）】\n\(beforeContext)")
        }
        userSections.append("【待改写片段】\n\(selection)")
        if !afterContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            userSections.append("【下文衔接（仅作定位参考）】\n\(afterContext)")
        }
        let cleanInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalRequirement = cleanInstruction.isEmpty
            ? "保留原意和人物视角，让文字更自然、更有画面感。"
            : cleanInstruction
        userSections.append("【改写要求】\n\(finalRequirement)")
        return userSections.joined(separator: "\n\n")
    }
}
