import CoreTextKit
import Foundation

/// Muse 提示词模板与辅助格式化函数。
enum PromptLibrary {

    // MARK: - 写作与上下文块模板

    /// Agent自由写作基础规范（默认技能）。
    static let freeWritingAgentBase = """
    适用于各类写作、续写、润色、重写及相关讨论。
    准确理解用户意图。生成内容仅作为对话候选稿，是否写入、编辑或追加到正文，由用户决定。
    回顾前文时，可调用只读工具精读已写正文，范围仅限续写锚点之前。
    依据现有资料作答，缺失信息如实说明。讨论问题时直接回答，收到写作要求再输出正文。
    清晰区分确切事实与待确认的推测。回复紧扣当下需求，直接呈现结果。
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
    这是本书当前唯一有效的正文版本。续写任务直接承接正文末句之后的新内容，保持衔接自然、情节连贯；已有内容直接跳过。
    若当前指令要求分析、建议等非正文任务，直接按指令完成。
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

    static let continueLatestBubbleInstruction = "继续当前最新气泡：优先从本轮提供的「指定续写锚点」末尾之后接续；无指定锚点时，从「当前书稿正文」末尾之后接续。直接输出新增内容，保持情节、人物与语气连贯。"

    static let continueLastFragmentInstruction = "上一条助手消息是同一条回复已生成的末尾片段。请直接承接该片段最后一个字符之后的新内容，保持上下文、语气与格式连续。"

    static let rewriteBaseInstruction = "仅改写【待改写片段】，完整保留未要求改动的人物事实、视角、时态与上下文衔接。仅输出改写后的纯文本片段本身，省去引号、Markdown 标记、前后文与解释文字。"

    // MARK: - 模板渲染与格式化

    static func render(_ template: String, _ values: [String: String]) -> String {
        PromptTemplate.render(template, values)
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
