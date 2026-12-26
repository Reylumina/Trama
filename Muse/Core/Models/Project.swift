import CoreContextKit
import CoreModelKit
import CoreTextKit
import Foundation

/// 书项目的完整载荷数据。
///
/// 正文按页存储；`payload.json` 只保留对话、请求快照与书级配置。
struct ProjectPayload: Codable {
    /// 内存中的正文；正文页落盘后 `payload.json` 不再重复写入。
    var manuscript: String
    var chapters: [Chapter]
    var messages: [ChatMessage]
    /// 当前选中的正文锚点：续写从这里之后开始。nil 表示从正文末尾续写。
    var continuationAnchor: Int?
    /// 续写时发送整篇正文还是仅发送末尾片段。
    var bodyPromptSendWhole: Bool
    /// 仅发送末尾正文时截取的码点上限，默认 4000。
    var bodyPromptTailCodePoints: Int
    /// 历史对话 ReFold 可逆折叠边界。
    var reFoldBoundary: ReFoldBoundary = ReFoldBoundary()

    /// 新建书与存档导入共用的默认值，避免两处写死不同数字。
    static let defaultBodyPromptTailCodePoints = 4_000
    /// 输入框未发出的草稿。
    var composerDraft: String
    /// 历史请求快照，记录每次生成实际发出的完整 messages 与预算，用于「提示词回看」。
    var requestSnapshots: [RequestSnapshot]
    /// 「插入正文」的凭据栈，用于撤销。
    var bodyAppendReceipts: [BodyAppendReceipt]
    /// 上一次撤销的插入凭据。
    var lastBodyAppendUndo: BodyAppendReceipt?
    /// 正在流式生成的消息 ID。进程异常终止后，下次启动据此将消息标记为中断状态。
    var generatingMessageID: String?
    /// 已中断的消息 ID 列表。
    var interruptedMessageIDs: [String]?

    init(
        manuscript: String = "",
        chapters: [Chapter] = [],
        messages: [ChatMessage] = [],
        continuationAnchor: Int? = nil,
        bodyPromptSendWhole: Bool = false,
        bodyPromptTailCodePoints: Int = ProjectPayload.defaultBodyPromptTailCodePoints,
        reFoldBoundary: ReFoldBoundary = ReFoldBoundary(),
        composerDraft: String = "",
        requestSnapshots: [RequestSnapshot] = [],
        bodyAppendReceipts: [BodyAppendReceipt] = [],
        lastBodyAppendUndo: BodyAppendReceipt? = nil,
        generatingMessageID: String? = nil,
        interruptedMessageIDs: [String]? = nil
    ) {
        self.manuscript = manuscript
        self.chapters = chapters
        self.messages = messages
        self.continuationAnchor = continuationAnchor
        self.bodyPromptSendWhole = bodyPromptSendWhole
        self.bodyPromptTailCodePoints = bodyPromptTailCodePoints
        self.reFoldBoundary = reFoldBoundary
        self.composerDraft = composerDraft
        self.requestSnapshots = requestSnapshots
        self.bodyAppendReceipts = bodyAppendReceipts
        self.lastBodyAppendUndo = lastBodyAppendUndo
        self.generatingMessageID = generatingMessageID
        self.interruptedMessageIDs = interruptedMessageIDs
    }

    /// 上次进程在生成过程中异常终止：将 `generatingMessageID` 转换为中断标记。
    /// 返回被标记的消息 id；没有未完成的生成时返回 nil。
    @discardableResult
    mutating func recoverInterruptedGeneration() -> String? {
        guard let id = generatingMessageID else { return nil }
        generatingMessageID = nil
        var ids = interruptedMessageIDs ?? []
        if !ids.contains(id) { ids.append(id) }
        interruptedMessageIDs = ids
        return id
    }
}

extension ProjectPayload: StorableProjectPayload {
    init() {
        self.init(manuscript: "")
    }
}
