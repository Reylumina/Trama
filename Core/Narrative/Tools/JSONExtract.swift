import Foundation

/// 语料导入与报错回显共用的轻量 JSON 提取工具。
enum JSONExtract {

    /// 从可能包裹 markdown 代码块或解释文字的模型响应中切出首个完整 JSON 对象或数组。
    static func extractJSON(from raw: String) -> String? {
        let openBrace = Character(UnicodeScalar(0x7B))
        let openBracket: Character = "["
        var searchStart = raw.startIndex
        var attempts = 0
        while attempts < 64,
              let start = raw[searchStart...].firstIndex(where: { $0 == openBrace || $0 == openBracket }) {
            attempts += 1
            if let candidate = NarrativeJSONScanner.balancedJSONSlice(in: raw, from: start),
               let data = candidate.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return candidate
            }
            searchStart = raw.index(after: start)
        }
        return nil
    }

    /// 截断模型原始响应片段，供报错弹窗展示排查。
    static func snippet(_ raw: String, limit: Int = 600) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }
}
