import Foundation

/// UTF-16 边界对齐与安全切片工具，避免在代理对中间截断字符。
public enum UTF16Boundary {
    /// 将偏移向左对齐到完整字符边界；落在低代理项上且非起始位置时回退 1。
    public static func alignBackward(_ offset: Int, in ns: NSString) -> Int {
        let clamped = max(0, min(offset, ns.length))
        guard clamped > 0, clamped < ns.length else { return clamped }
        return UTF16.isTrailSurrogate(ns.character(at: clamped)) ? clamped - 1 : clamped
    }

    /// 将 UTF-16 码元数组的偏移向左对齐到完整字符边界。
    public static func alignBackward(_ offset: Int, in units: [UInt16]) -> Int {
        let clamped = max(0, min(offset, units.count))
        guard clamped > 0, clamped < units.count else { return clamped }
        return UTF16.isTrailSurrogate(units[clamped]) ? clamped - 1 : clamped
    }

    /// 将偏移向右对齐到完整字符边界；落在低代理项上且后方未越界时前进 1。
    public static func alignForward(_ offset: Int, in ns: NSString) -> Int {
        let clamped = max(0, min(offset, ns.length))
        guard clamped < ns.length else { return clamped }
        return UTF16.isTrailSurrogate(ns.character(at: clamped)) && clamped + 1 <= ns.length
            ? clamped + 1
            : clamped
    }

    /// 若 `[start, end)` 末尾悬空高代理项，则回退 `end`（不低于 `minEnd`）。
    public static func alignEndExcludingDanglingLead(
        _ end: Int,
        in ns: NSString,
        minEnd: Int = 0
    ) -> Int {
        let clamped = max(minEnd, min(end, ns.length))
        guard clamped > minEnd, clamped > 0, clamped <= ns.length else { return clamped }
        return UTF16.isLeadSurrogate(ns.character(at: clamped - 1)) ? clamped - 1 : clamped
    }

    /// 按 `[start, end)` UTF-16 区间提取子串，自动对齐代理对边界并钳制越界索引。
    public static func safeSubstring(in ns: NSString, start: Int, end: Int) -> String {
        let safeStart = alignBackward(start, in: ns)
        let safeEnd = alignEndExcludingDanglingLead(end, in: ns, minEnd: safeStart)
        return ns.substring(with: NSRange(location: safeStart, length: safeEnd - safeStart))
    }

    /// 按 `(location, length)` UTF-16 区间提取子串，自动钳制越界索引。
    public static func safeSubstring(in ns: NSString, location: Int, length: Int) -> String {
        safeSubstring(in: ns, start: location, end: location + max(0, length))
    }

    /// 将偏移向左对齐到完整组合字符序列起点。
    public static func alignComposedBackward(_ offset: Int, in ns: NSString) -> Int {
        let clamped = max(0, min(offset, ns.length))
        guard clamped < ns.length else { return clamped }
        return ns.rangeOfComposedCharacterSequence(at: clamped).location
    }

    /// 将切分终点对齐到覆盖 `end - 1` 的组合字符序列末尾。
    public static func alignComposedEnd(_ end: Int, in ns: NSString, minEnd: Int = 0) -> Int {
        let clampedEnd = max(minEnd, min(end, ns.length))
        guard clampedEnd > minEnd, ns.length > 0 else { return clampedEnd }
        let probe = max(minEnd, min(clampedEnd - 1, ns.length - 1))
        let composed = ns.rangeOfComposedCharacterSequence(at: probe)
        return min(ns.length, max(minEnd, composed.location + composed.length))
    }

    /// 按组合字符边界安全截取前缀 `[0, offset)`。
    public static func safePrefix(_ ns: NSString, upTo offset: Int) -> (text: String, offset: Int) {
        let safeOffset = alignComposedBackward(offset, in: ns)
        return (ns.substring(to: safeOffset), safeOffset)
    }

    /// 按组合字符边界安全截取后缀 `[offset, length)`。
    public static func safeSuffix(_ ns: NSString, from offset: Int) -> (text: String, offset: Int) {
        let clamped = max(0, min(offset, ns.length))
        guard clamped < ns.length else { return ("", ns.length) }
        let safeOffset = ns.rangeOfComposedCharacterSequence(at: clamped).location
        return (ns.substring(from: safeOffset), safeOffset)
    }

    /// 按末尾 `limit` 个 Unicode 标量逆向切片，复杂度 O(limit)。
    public static func codePointTail(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let scalars = text.unicodeScalars
        var index = scalars.endIndex
        var count = 0
        while index > scalars.startIndex, count < limit {
            index = scalars.index(before: index)
            count += 1
        }
        return index == scalars.startIndex ? text : String(scalars[index...])
    }
}
