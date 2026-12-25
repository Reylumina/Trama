import Foundation

/// 书架项目元数据，时间字段按 ISO8601 落盘。
struct Project: Identifiable, Codable, Hashable {
    /// 导入、新建或缺少标题时统一显示的占位书名。
    static let untitledTitle = "未命名书项目"

    var id: String
    var title: String
    var synopsis: String
    var updatedAt: Date
    /// 乐观并发用的修订号，每次保存 +1。
    var revision: Int
    /// 封面图（base64 编码的 PNG）。
    var coverImagePayload: String?
    /// 分支（平行稿）归属：同一根的所有分支共享 `branchRootId`。
    var branchRootId: String
    var branchOrder: Int
    /// 非 nil 表示在回收站里。
    var trashedAt: Date?
    /// 正文字符数（正文懒加载时，书架和字数不依赖解密全文）。
    var bodyCharacterCount: Int?
    /// 正文 UTF-16 长度（光标、锚点边界用）。
    var bodyUTF16Length: Int?

    var isTrashed: Bool { trashedAt != nil }

    /// 封面身份种子：同一根的分支沿用母本的种子，书架上一本和它的平行稿
    /// 拿到同一组纸色与图标；没有分支归属时用它自己的 id。
    var coverSeed: String { branchRootId.isEmpty ? id : branchRootId }

    init(
        id: String = UUID().uuidString,
        title: String,
        synopsis: String = "",
        updatedAt: Date = Date(),
        revision: Int = 0,
        coverImagePayload: String? = nil,
        branchRootId: String = "",
        branchOrder: Int = 0,
        trashedAt: Date? = nil,
        bodyCharacterCount: Int? = nil,
        bodyUTF16Length: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.synopsis = synopsis
        self.updatedAt = updatedAt
        self.revision = revision
        self.coverImagePayload = coverImagePayload
        self.branchRootId = branchRootId.isEmpty ? id : branchRootId
        self.branchOrder = branchOrder
        self.trashedAt = trashedAt
        self.bodyCharacterCount = bodyCharacterCount
        self.bodyUTF16Length = bodyUTF16Length
    }
}

/// 「插入正文」凭据，记录插入偏移与原文，用于撤销。
struct BodyAppendReceipt: Identifiable, Codable, Hashable {
    var id: String
    /// 插入处的 UTF-16 偏移。
    var location: Int
    var text: String
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        location: Int,
        text: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.location = location
        self.text = text
        self.createdAt = createdAt
    }
}

/// 一次生成请求的快照。
///
/// 每次生成记录实际发出的 messages、估算 token 与预算上限，供「提示词回看」排查。
struct RequestSnapshot: Identifiable, Codable, Hashable {
    var id: String
    var createdAt: Date
    var modelId: String
    /// 这次请求用了哪些块，例如 `preset:global`、`body:authoritative`。
    var sourceIds: [String]
    var messages: [LLMMessage]
    var estimatedInputTokens: Int
    var inputBudgetTokens: Int
    var modelContextWindowTokens: Int
    var outputReserveTokens: Int
    /// 为满足上下文预算限制而裁剪的历史消息条数。
    var omittedHistoryMessages: Int

    init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        modelId: String = "",
        sourceIds: [String] = [],
        messages: [LLMMessage] = [],
        estimatedInputTokens: Int = 0,
        inputBudgetTokens: Int = 0,
        modelContextWindowTokens: Int = 0,
        outputReserveTokens: Int = 0,
        omittedHistoryMessages: Int = 0
    ) {
        self.id = id
        self.createdAt = createdAt
        self.modelId = modelId
        self.sourceIds = sourceIds
        self.messages = messages
        self.estimatedInputTokens = estimatedInputTokens
        self.inputBudgetTokens = inputBudgetTokens
        self.modelContextWindowTokens = modelContextWindowTokens
        self.outputReserveTokens = outputReserveTokens
        self.omittedHistoryMessages = omittedHistoryMessages
    }
}

/// 章节标题在正文中的 UTF-16 偏移索引。
struct Chapter: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    /// 在 `ProjectPayload.manuscript` 中的 UTF-16 偏移。
    var location: Int

    init(id: String = UUID().uuidString, title: String, location: Int) {
        self.id = id
        self.title = title
        self.location = location
    }
}

/// 书项目的完整载荷数据。
///
/// 与正文分页分离存储，避免常规写作落盘重复重写整本正文。
struct ProjectPayload: Codable {
    /// 正文。
    var manuscript: String
    var chapters: [Chapter]
    /// 码字机对话。
    var messages: [ChatMessage]
    /// 当前选中的正文锚点：续写从这里之后开始。nil 表示从正文末尾续写。
    var continuationAnchor: Int?
    /// 续写时发送整篇正文还是仅发送末尾片段。
    var bodyPromptSendWhole: Bool
    /// 仅发送末尾正文时截取的码点上限，默认 4000。
    var bodyPromptTailCodePoints: Int

    /// 新建书与存档导入共用的默认值，避免两处写死不同数字。
    static let defaultBodyPromptTailCodePoints = 4_000
    /// 阅读页滚动位置（UTF-16 偏移）。
    var readerOffset: Int
    /// 阅读书签位置。
    var readerBookmarkOffset: Int
    /// 本书启用的宇宙条目 ID 列表。
    var enabledUniverseEntryIDs: [String]
    /// 输入框未发出的草稿。
    var composerDraft: String
    /// 历史请求快照，记录每次生成实际发出的完整 messages 与预算，用于「提示词回看」。
    var requestSnapshots: [RequestSnapshot]
    /// 「插入正文」的凭据栈，用于撤销。
    var bodyAppendReceipts: [BodyAppendReceipt]
    /// 上一次撤销的插入凭据。
    var lastBodyAppendUndo: BodyAppendReceipt?
    /// 正在流式生成的消息 ID。进程异常终止后，下次启动据此将消息标记为中断状态（本地状态，不导出）。
    var generatingMessageID: String?
    /// 已中断的消息 ID 列表（本地状态，不导出）。
    var interruptedMessageIDs: [String]?
    /// 本场正文起始位置（UTF-16 偏移）：设置后仅发送该位置之后的正文，前文改由摘要与档案承接。
    var sceneBoundaryOffset: Int?

    init(
        manuscript: String = "",
        chapters: [Chapter] = [],
        messages: [ChatMessage] = [],
        continuationAnchor: Int? = nil,
        sceneBoundaryOffset: Int? = nil,
        bodyPromptSendWhole: Bool = false,
        bodyPromptTailCodePoints: Int = ProjectPayload.defaultBodyPromptTailCodePoints,
        readerOffset: Int = 0,
        readerBookmarkOffset: Int = 0,
        enabledUniverseEntryIDs: [String] = [],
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
        self.sceneBoundaryOffset = sceneBoundaryOffset
        self.bodyPromptSendWhole = bodyPromptSendWhole
        self.bodyPromptTailCodePoints = bodyPromptTailCodePoints
        self.readerOffset = readerOffset
        self.readerBookmarkOffset = readerBookmarkOffset
        self.enabledUniverseEntryIDs = enabledUniverseEntryIDs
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
