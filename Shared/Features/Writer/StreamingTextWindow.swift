import Foundation

/// 流式文本滑动窗口：维持末尾可见范围，避免逐字符平移引发全量重排。
///
/// 达到 `maxCharacters + trimStep` 阈值时批量裁剪头部文本，保持以追加模式更新 `UITextView`。
struct StreamingTextWindow {
    let maxCharacters: Int
    let trimStep: Int
    private(set) var baseOffset = 0

    init(maxCharacters: Int = 6_000, trimStep: Int = 2_000) {
        self.maxCharacters = max(1, maxCharacters)
        self.trimStep = max(1, trimStep)
    }

    /// 返回要渲染的切片（`Substring`）、切片字符数，以及是否发生窗口重置与是否需要前置省略号。
    mutating func renderedSlice(
        _ fullText: String,
        characterCount: Int? = nil
    ) -> (slice: Substring, sliceCount: Int, prefixed: Bool, reset: Bool) {
        let count = characterCount ?? fullText.count
        if count <= maxCharacters {
            let reset = baseOffset != 0
            baseOffset = 0
            return (fullText[...], count, false, reset)
        }
        // 文本被替换成更短内容时，旧 baseOffset 可能已经越过新结尾。
        if count <= baseOffset || baseOffset == 0 || count - baseOffset > maxCharacters + trimStep {
            let (start, alignedDistanceFromEnd) = alignedTailStart(in: fullText)
            baseOffset = max(0, count - alignedDistanceFromEnd)
            return (fullText[start...], alignedDistanceFromEnd, true, true)
        }

        let tailLength = count - baseOffset
        let start = fullText.index(
            fullText.endIndex,
            offsetBy: -tailLength,
            limitedBy: fullText.startIndex
        ) ?? fullText.startIndex
        return (fullText[start...], tailLength, true, false)
    }

    /// 返回完整 `String` 的便捷重载。
    mutating func rendered(
        _ fullText: String,
        characterCount: Int? = nil
    ) -> (text: String, reset: Bool) {
        let result = renderedSlice(fullText, characterCount: characterCount)
        if result.prefixed {
            return ("…\n" + result.slice, result.reset)
        }
        return (String(result.slice), result.reset)
    }

    private static let maxAlignmentLookahead = 500

    /// 从末尾反向定位窗口起点，再向前最多 `maxAlignmentLookahead` 个字符对齐到段落换行处，避免把行内 `**` / `*` 截成单边标记。
    private func alignedTailStart(in text: String) -> (index: String.Index, distanceFromEnd: Int) {
        let rawStart = text.index(
            text.endIndex,
            offsetBy: -maxCharacters,
            limitedBy: text.startIndex
        ) ?? text.startIndex
        if let newline = text[rawStart...].firstIndex(of: "\n") {
            let next = text.index(after: newline)
            let lookahead = text.distance(from: rawStart, to: next)
            if lookahead <= Self.maxAlignmentLookahead {
                return (next, max(0, maxCharacters - lookahead))
            }
        }
        let dist = rawStart == text.startIndex ? text.distance(from: text.startIndex, to: text.endIndex) : maxCharacters
        return (rawStart, dist)
    }
}
