import CoreNarrativeKit
import Foundation

/// 从 AI 返回的 JSON 文本中提取结构化语料条目。
enum CorpusExtractParser {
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

    static func parseEntries(from raw: String) -> [CorpusEntry] {
        guard let json = JSONExtract.extractJSON(from: raw),
              let data = json.data(using: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let items: [ExtractedCorpusItem]
        if let wrapped = try? decoder.decode(ExtractedCorpusResponse.self, from: data),
           let list = wrapped.entries {
            items = list
        } else if let list = try? decoder.decode([ExtractedCorpusItem].self, from: data) {
            items = list
        } else {
            return []
        }
        return items.compactMap { $0.toCorpusEntry() }
    }
}
