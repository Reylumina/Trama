// 世界刷新用的正文切段：按 token 预算切片，尽量在换行处断开。

import CoreContextKit
import Foundation

/// 把正文切成可单独送给模型的片段。
enum WorldDigest {
    /// 段间重叠 token 数，避免跨段人名与因果被切断。
    static let overlapTokens = 96

    /// 一个正文分段：文本与在全文里的码点范围。
    ///
    /// 包含分段序号与在全文中的码点区间，为提示词提供精确上下文定位信息。
    struct Chunk: Hashable {
        let text: String
        /// 0-based 起点。
        let startCodePoint: Int
        /// 0-based 终点，开区间。
        let endCodePoint: Int
    }

    /// 按 token 预算切段，段间保留 overlapTokens 回退。
    ///
    /// 中文按 1 字 ≈ 1 token，英文/数字按 0.28，与预算使用同一套权重，
    /// 避免按固定字符数切分导致英文书超预算或古文过碎。
    static func chunks(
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

            // 保障游标每次至少推进一个字符，防止死循环。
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

            // 从段尾回退预设重叠 token 数作为下一分段起点，优先对齐换行符。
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
