import Foundation

/// 结构化模型响应共用的 JSON 片段扫描、提取与字段读取工具。
enum JSONExtract {

    /// 从 `start` 起做花括号/方括号平衡扫描并返回首个完整闭合片段。
    static func balancedJSONSlice(in raw: String, from start: String.Index) -> String? {
        var expectedClosers: [Character] = []
        var inString = false
        var escaping = false

        for index in raw[start...].indices {
            let character = raw[index]
            if inString {
                if escaping {
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            if character == "\"" {
                inString = true
            } else if character == "{" {
                expectedClosers.append("}")
            } else if character == "[" {
                expectedClosers.append("]")
            } else if character == "}" || character == "]" {
                guard expectedClosers.last == character else { return nil }
                expectedClosers.removeLast()
                if expectedClosers.isEmpty {
                    return String(raw[start...index])
                }
            }
        }
        return nil
    }

    /// 懒扫描候选完整 JSON 片段，交由 `accept` 判定或直接解码，避免预解析开销。
    static func firstMatchingSlice<T>(
        in raw: String,
        allowArrays: Bool,
        maxAttempts: Int = 64,
        accept: (String, Data) -> T?
    ) -> (result: T?, sawCandidate: Bool) {
        var searchStart = raw.startIndex
        var attempts = 0
        var sawCandidate = false

        while attempts < maxAttempts,
              let start = raw[searchStart...].firstIndex(where: { $0 == "{" || (allowArrays && $0 == "[") }) {
            attempts += 1
            if let candidate = balancedJSONSlice(in: raw, from: start),
               let data = candidate.data(using: .utf8) {
                sawCandidate = true
                if let matched = accept(candidate, data) {
                    return (matched, true)
                }
            }
            searchStart = raw.index(after: start)
        }
        return (nil, sawCandidate)
    }

    /// 从模型响应中提取首个合法 JSON 对象或数组。
    static func extractJSON(from raw: String, allowArrays: Bool = true) -> String? {
        firstMatchingSlice(in: raw, allowArrays: allowArrays) { candidate, data in
            guard let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
            if allowArrays { return candidate }
            return parsed is [String: Any] ? candidate : nil
        }.result
    }

    /// 从模型响应中提取首个合法 JSON 对象。
    static func extractFirstJSONObject(from raw: String) -> String? {
        extractJSON(from: raw, allowArrays: false)
    }

    /// 按优先级读取字典中首个非空且已去空白的字符串值。
    static func firstNonEmptyString(_ dict: [String: Any], keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }

    /// 截断模型原始响应片段，供报错弹窗展示排查。
    static func snippet(_ raw: String, limit: Int = 600) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }
}
