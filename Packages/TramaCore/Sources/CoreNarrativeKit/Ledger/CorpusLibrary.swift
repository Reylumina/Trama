import Foundation

/// 语料收集库。
public struct CorpusLibrary: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var entries: [CorpusEntry]
    public var enabled: Bool
    public var createdAt: Date
    /// 语料提取规则提示词。
    public var rules: String
    public var deletedTextKeys: [String]

    public init(
        id: String = UUID().uuidString,
        name: String,
        entries: [CorpusEntry] = [],
        enabled: Bool = true,
        createdAt: Date = Date(),
        rules: String = "",
        deletedTextKeys: [String] = []
    ) {
        self.id = id
        self.name = name
        self.entries = entries
        self.enabled = enabled
        self.createdAt = createdAt
        self.rules = rules
        self.deletedTextKeys = deletedTextKeys
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        entries = try container.decodeIfPresent([CorpusEntry].self, forKey: .entries) ?? []
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        rules = try container.decodeIfPresent(String.self, forKey: .rules) ?? ""
        deletedTextKeys = try container.decodeIfPresent([String].self, forKey: .deletedTextKeys) ?? []
    }
}

public extension CorpusEntry {
    /// 关键词搜索的合并文本：标题 / 原句 / 分类 / 标签，用于内存过滤。
    var searchableText: String {
        ([title, text, category, tags.joined(separator: " ")]).joined(separator: "\n")
    }

    /// 列表摘要：折叠换行，避免一条语料把列表撑开。
    var summary: String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed
    }
}

/// 语料搜索条件：关键词按空白拆词并在「标题 / 原句 / 分类 / 标签」中全部命中（AND），分类与标签精确筛选。
public struct CorpusQuery: Equatable, Sendable {
    public var keyword: String
    public var category: String?
    public var tag: String?

    public init(keyword: String = "", category: String? = nil, tag: String? = nil) {
        self.keyword = keyword
        self.category = category
        self.tag = tag
    }

    /// 搜索词。空关键词 → 不需要关键词过滤。
    public var tokens: [String] {
        Self.tokens(in: keyword)
    }

    public var isActive: Bool {
        !tokens.isEmpty || category != nil || tag != nil
    }

    public static func tokens(in keyword: String) -> [String] {
        keyword
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// 预处理关键词后再批量过滤，避免对每条语料重复拆分和转小写。
    public func filtered(_ entries: [CorpusEntry]) -> [CorpusEntry] {
        let words = tokens.map { $0.lowercased() }
        return entries.filter { entry in
            if let category, entry.category != category { return false }
            if let tag, !entry.tags.contains(tag) { return false }
            guard !words.isEmpty else { return true }
            let haystack = entry.searchableText.lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }
}
