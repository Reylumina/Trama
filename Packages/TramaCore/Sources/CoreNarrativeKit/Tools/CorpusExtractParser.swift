import Foundation

/// 从 AI 返回的 JSON 文本中提取结构化语料条目。
public enum CorpusExtractParser {
    private struct ExtractedCorpusResponse: Decodable {
        let entries: [ExtractedCorpusItem]?
    }

    private struct ExtractedCorpusItem: Decodable {
        let title: String?
        let text: String?
        let sentence: String?
        let category: String?
        let tags: [String]?

        func toCorpusEntry() -> CorpusEntry? {
            let resolvedText = (text ?? sentence ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !resolvedText.isEmpty else { return nil }
            let resolvedTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedCategory = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTags = (tags ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return CorpusEntry(
                source: "AI提取",
                title: resolvedTitle.isEmpty ? String(resolvedText.prefix(16)) : resolvedTitle,
                text: resolvedText,
                category: resolvedCategory,
                tags: resolvedTags
            )
        }
    }

    public static func parseEntries(from raw: String) -> [CorpusEntry] {
        let items: [ExtractedCorpusItem]
        if let wrapped = JSONExtract.decode(ExtractedCorpusResponse.self, from: raw, allowArrays: false),
           let list = wrapped.entries {
            items = list
        } else if let list = JSONExtract.decode([ExtractedCorpusItem].self, from: raw, allowArrays: true) {
            items = list
        } else {
            return []
        }
        return items.compactMap { $0.toCorpusEntry() }
    }
}
