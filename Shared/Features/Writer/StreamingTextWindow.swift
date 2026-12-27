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

    /// 返回要渲染的切片（零整窗 String 拷贝），以及是否发生了窗口重置与是否需要前置省略号。
    mutating func renderedSlice(
        _ fullText: String,
        characterCount: Int? = nil
    ) -> (slice: Substring, prefixed: Bool, reset: Bool) {
        let count = characterCount ?? fullText.count
        if count <= maxCharacters {
            let reset = baseOffset != 0
            baseOffset = 0
            return (fullText[...], false, reset)
        }
        // 文本被替换成更短内容时，旧 baseOffset 可能已经越过新结尾。
        if count <= baseOffset {
            baseOffset = alignedOffset(in: fullText, target: count - maxCharacters)
            let start = fullText.index(fullText.startIndex, offsetBy: baseOffset)
            return (fullText[start...], true, true)
        }

        if baseOffset == 0 || count - baseOffset > maxCharacters + trimStep {
            baseOffset = alignedOffset(in: fullText, target: count - maxCharacters)
            let start = fullText.index(fullText.startIndex, offsetBy: baseOffset)
            return (fullText[start...], true, true)
        }

        let start = fullText.index(fullText.startIndex, offsetBy: baseOffset)
        return (fullText[start...], true, false)
    }

    /// 兼容旧调用的 `String` 返回版本。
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

    /// 尽量对齐到段落边界，避免把行内 `**` / `*` 截成单边标记。
    private func alignedOffset(in text: String, target: Int) -> Int {
        let clamped = max(0, min(target, text.count))
        let start = text.index(text.startIndex, offsetBy: clamped)
        if let newline = text[start...].firstIndex(of: "\n") {
            let next = text.index(after: newline)
            let offset = text.distance(from: text.startIndex, to: next)
            if offset - clamped <= Self.maxAlignmentLookahead {
                return offset
            }
        }
        return clamped
    }
}
