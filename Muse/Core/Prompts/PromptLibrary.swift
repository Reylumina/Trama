import Foundation

/// Muse 提示词模板与辅助格式化函数。
enum PromptLibrary {

    // MARK: - 写作与上下文块模板

    /// 自由写作 Agent 基础规范（默认技能）。
    static let freeWritingAgentBase = """
    适用：所有写作、续写、润色、重写和相关讨论。
    直接理解自然语言意图。写作结果只作为聊天候选，不把正文写入当成模型已经执行的动作；由用户决定是否编辑或追加。
    需要回忆前文时，可以调用只读工具精读已写正文；工具只能读到续写锚点之前的内容。
    只依据本次请求明确提供的资料，不假装已读取未提供的内容。讨论问题就回答问题，用户要求写作时再输出正文。
    不暴露思维链，不捏造资料，不把不确定信息伪装成事实，不输出固定流程或工作清单。
    """

    static let skillBlockTemplate = """
    # {{技能名}}
    {{技能内容}}
    """

    static let stylePreferenceTemplate = """
    用户确认的写作偏好：
    {{aiFlavorRules}}
    """

    static let authoritativeBodyTemplate = """
    【当前书稿正文｜{{范围}}】
    这是本书当前唯一有效的正文版本。续写任务只能从正文末尾之后生成，不得复述、改写或重新输出已有正文，尤其不得重复最后一句或最后一段；只输出新增内容。
    如果当前指令要求分析、建议等非正文任务，按该指令完成，不要把续写规则套用到任务结果。
    【正文开始】
    {{正文}}
    【正文结束｜以上均为已存在正文，续写从最后一个可见字符之后开始】
    """

    static let continuationAnchorTemplate = """
    【指定续写锚点｜已有回复末尾，仅用于定位，不代表已写入正文】
    {{锚点文本}}
    【锚点结束｜只从该处之后生成新内容】
    """

    // MARK: - 续写与改写指令

    static let continueLatestBubbleInstruction = "继续当前最新气泡：优先从本轮明确提供的“指定续写锚点”最后一个字符之后生成；若没有指定锚点，则从“当前书稿正文”标记的末尾之后继续。不要复述、改写或重新输出锚点及已有正文，只输出新增内容，保持情节、人物与语气连续。"

    static let continueLastFragmentInstruction = "上一条助手消息只是同一条回复已经生成的末尾片段。请直接从该片段最后一个字符之后继续；不要复述、改写或重复片段中的内容，不要总结，保持上下文、语气和格式连续。"

    static let rewriteBaseInstruction = "只改写【待改写片段】，严格保留未要求改动的人物事实、视角、时态与上下文衔接。只输出改写后的片段本身，不重复上下文、不解释、不加引号、不使用 Markdown、不复述要求。"

    // MARK: - 模板渲染与格式化

    static func render(_ template: String, _ values: [String: String]) -> String {
        var out = template
        for (key, value) in values {
            out = out.replacingOccurrences(of: "{{" + key + "}}", with: value)
        }
        return out
    }

    enum BodyRange: Equatable {
        case anchorPrefix(count: Int)
        case full
        case tail(count: Int)

        var label: String {
            switch self {
            case .anchorPrefix(let count): return "锚点前 " + String(count) + " 字"
            case .full: return "全文"
            case .tail(let count): return "末尾 " + String(count) + " 字"
            }
        }
    }
}
