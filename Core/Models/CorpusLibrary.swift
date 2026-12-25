import Foundation

/// 语料收集库条目。
struct CorpusEntry: Identifiable, Codable, Hashable {
    var id: String
    /// 来源片段编号（如 `C0`、`C1` 或 `distill-1`）。
    var source: String
    var title: String
    /// 逐字节选原文。
    var text: String
    var category: String
    var tags: [String]
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        source: String,
        title: String,
        text: String,
        category: String = "",
        tags: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.text = text
        self.category = category
        self.tags = tags
        self.createdAt = createdAt
    }
}

/// 语料收集库。
struct CorpusLibrary: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var entries: [CorpusEntry]
    var enabled: Bool
    var createdAt: Date
    /// 语料提取规则提示词。
    var rules: String
    var deletedTextKeys: [String]
    /// 旧版单书语料兼容字段；nil 表示全应用共享语料库。
    var projectID: String?

    init(
        id: String = UUID().uuidString,
        name: String,
        entries: [CorpusEntry] = [],
        enabled: Bool = true,
        createdAt: Date = Date(),
        rules: String = "",
        deletedTextKeys: [String] = [],
        projectID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.entries = entries
        self.enabled = enabled
        self.createdAt = createdAt
        self.rules = rules
        self.deletedTextKeys = deletedTextKeys
        self.projectID = projectID
    }
}

extension CorpusEntry {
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
struct CorpusQuery: Equatable {
    var keyword: String = ""
    var category: String?
    var tag: String?

    /// 搜索词。空关键词 → 不需要关键词过滤。
    var tokens: [String] {
        Self.tokens(in: keyword)
    }

    var isActive: Bool {
        !tokens.isEmpty || category != nil || tag != nil
    }

    static func tokens(in keyword: String) -> [String] {
        keyword
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// 预先处理关键词后再统一执行批量过滤，避免对每条语料重复执行 split 与 lowercase 操作。
    func filtered(_ entries: [CorpusEntry]) -> [CorpusEntry] {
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
