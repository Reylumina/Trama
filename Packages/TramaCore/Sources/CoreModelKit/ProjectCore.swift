import Foundation

/// 书架项目元数据，时间字段按 ISO8601 落盘。
public struct Project: Identifiable, Codable, Hashable, Sendable {
    /// 导入、新建或缺少标题时统一显示的占位书名。
    public static let untitledTitle = "未命名书项目"

    public var id: String
    public var title: String
    public var synopsis: String
    public var updatedAt: Date
    /// 乐观并发用的修订号，每次保存 +1。
    public var revision: Int
    /// 封面图（base64 编码的 PNG）。
    public var coverImagePayload: String?
    /// 分支（平行稿）归属：同一根的所有分支共享 `branchRootId`。
    public var branchRootId: String
    public var branchOrder: Int
    /// 非 nil 表示在回收站里。
    public var trashedAt: Date?
    /// 正文字符数（正文懒加载时，书架和字数不依赖解密全文）。
    public var bodyCharacterCount: Int?
    /// 正文 UTF-16 长度（光标、锚点边界用）。
    public var bodyUTF16Length: Int?

    public var isTrashed: Bool { trashedAt != nil }

    /// 新建时允许空书名；书架、回收站与提示文案统一显示占位，不写回模型。
    public var shelfTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Project.untitledTitle : trimmed
    }

    /// 封面身份种子：同一根的分支沿用母本的种子，没有分支归属时用它自己的 id。
    public var coverSeed: String { branchRootId.isEmpty ? id : branchRootId }

    public init(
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
public struct BodyAppendReceipt: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    /// 插入处的 UTF-16 偏移。
    public var location: Int
    public var text: String
    public var createdAt: Date

    public init(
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
public struct RequestSnapshot: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var createdAt: Date
    public var modelId: String
    public var sourceIds: [String]
    public var messages: [LLMMessage]
    public var estimatedInputTokens: Int
    public var inputBudgetTokens: Int
    public var modelContextWindowTokens: Int
    public var outputReserveTokens: Int
    public var omittedHistoryMessages: Int

    public init(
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
