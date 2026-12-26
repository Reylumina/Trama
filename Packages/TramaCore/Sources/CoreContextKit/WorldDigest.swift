import Foundation

/// 把正文切成可单独送给模型的片段，按 token 预算切片并尽量在换行处断开。
public enum WorldDigest {
    /// 段间重叠 token 数，避免跨段人名与因果被切断。
    public static let overlapTokens = 96

    /// 正文分段：文本与在全文中的 0-based 码点区间（半开）。
    public struct Chunk: Hashable, Sendable {
        public let text: String
        public let startCodePoint: Int
        public let endCodePoint: Int

        public init(text: String, startCodePoint: Int, endCodePoint: Int) {
            self.text = text
            self.startCodePoint = startCodePoint
            self.endCodePoint = endCodePoint
        }
    }

    /// 按 token 预算切段，段间保留 `overlapTokens` 回退。
    public static func chunks(
        of text: String,
        tokenBudget: Int,
        overlapTokens: Int = overlapTokens
    ) -> [Chunk] {
        guard !text.isEmpty, tokenBudget > 0 else { return [] }

        var result: [Chunk] = []
        var start = text.startIndex
        var startCodePoint = 0

        while start < text.endIndex {
            var cursor = start
            var tokens = 0.0
            let budget = Double(tokenBudget)
            let softLimit = budget * 0.58
            var newlineBreak: String.Index?

            while cursor < text.endIndex {
                let character = text[cursor]
                let weight = character.unicodeScalars.reduce(0.0) {
                    $0 + TokenEstimator.weight(of: $1)
                }
                if tokens + weight > budget { break }
                tokens += weight
                let after = text.index(after: cursor)
                if character == "\n", tokens >= softLimit {
                    newlineBreak = after
                }
                cursor = after
            }

            if cursor == start {
                cursor = text.index(after: start)
            }

            var end = cursor
            if end < text.endIndex, let newlineBreak, newlineBreak > start, newlineBreak <= end {
                end = newlineBreak
            }

            let chunkText = String(text[start..<end])
            let endCodePoint = startCodePoint + chunkText.unicodeScalars.count
            result.append(Chunk(
                text: chunkText,
                startCodePoint: startCodePoint,
                endCodePoint: endCodePoint
            ))
            if end == text.endIndex { break }

            var back = end
            var overlap = 0.0
            while back > start {
                let previous = text.index(before: back)
                overlap += text[previous].unicodeScalars.reduce(0.0) {
                    $0 + TokenEstimator.weight(of: $1)
                }
                back = previous
                if overlap >= Double(overlapTokens) { break }
            }
            if let newline = text[back..<end].firstIndex(of: "\n") {
                back = text.index(after: newline)
            }
            if back > start {
                startCodePoint = endCodePoint
                    - String(text[back..<end]).unicodeScalars.count
                start = back
            } else {
                startCodePoint = endCodePoint
                start = end
            }
        }

        return result
    }
}
