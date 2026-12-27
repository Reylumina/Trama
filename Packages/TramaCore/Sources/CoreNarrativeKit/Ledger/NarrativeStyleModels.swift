import Foundation

/// 语料收集库条目。
public struct CorpusEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    /// 来源片段编号（如 `C0`、`C1` 或 `distill-1`）。
    public var source: String
    public var title: String
    /// 逐字节选原文。
    public var text: String
    public var category: String
    public var tags: [String]
    public var registerProfile: StyleDistiller.RegisterProfile?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        source: String,
        title: String,
        text: String,
        category: String = "",
        tags: [String] = [],
        registerProfile: StyleDistiller.RegisterProfile? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.text = text
        self.category = category
        self.tags = tags
        self.registerProfile = registerProfile
        self.createdAt = createdAt
    }
}

/// 本书文风档案：保存仿写模板、笔记与代表性示范节选。
public struct StyleDistillation: Codable, Hashable, Sendable {
    public var styleTemplate: String
    public var styleNotes: String
    public var centroidExemplar: CorpusEntry?
    public var exemplars: [CorpusEntry]
    /// 全书对白占比基线（0.0–1.0），用于筛选范例与纠正尾段对白过多。
    public var baselineDialogueRatio: Double?

    public var isEmpty: Bool {
        styleTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && styleNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && centroidExemplar == nil
            && exemplars.isEmpty
    }

    public init(
        styleTemplate: String = "",
        styleNotes: String = "",
        centroidExemplar: CorpusEntry? = nil,
        exemplars: [CorpusEntry] = [],
        baselineDialogueRatio: Double? = nil
    ) {
        self.styleTemplate = styleTemplate
        self.styleNotes = styleNotes
        self.centroidExemplar = centroidExemplar
        self.exemplars = exemplars
        self.baselineDialogueRatio = baselineDialogueRatio
    }
}

/// 静态中文文风密度检查报告：记录每千字频次指标与标红原文片段。
public struct StyleLintReport: Codable, Hashable, Sendable {
    public var metricsPer1KChars: [String: Double]
    public var flaggedSpans: [TextSpanAnchor]
    public var checkedAt: Date

    public init(
        metricsPer1KChars: [String: Double] = [:],
        flaggedSpans: [TextSpanAnchor] = [],
        checkedAt: Date = Date()
    ) {
        self.metricsPer1KChars = metricsPer1KChars
        self.flaggedSpans = flaggedSpans
        self.checkedAt = checkedAt
    }
}
