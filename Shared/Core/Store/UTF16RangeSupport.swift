import Foundation

/// UTF-16 边界对齐与安全切片工具，避免在代理对中间截断字符。
enum UTF16Boundary {
    /// 将偏移向左对齐到完整字符边界；落在低代理项上且非起始位置时回退 1。
    static func alignBackward(_ offset: Int, in ns: NSString) -> Int {
        let clamped = max(0, min(offset, ns.length))
        guard clamped > 0, clamped < ns.length else { return clamped }
        return UTF16.isTrailSurrogate(ns.character(at: clamped)) ? clamped - 1 : clamped
    }

    /// 对 UTF-16 码元数组执行向左对齐，用于逐码元比较场景。
    static func alignBackward(_ offset: Int, in units: [UInt16]) -> Int {
        let clamped = max(0, min(offset, units.count))
        guard clamped > 0, clamped < units.count else { return clamped }
        return UTF16.isTrailSurrogate(units[clamped]) ? clamped - 1 : clamped
    }

    /// 将偏移向右对齐到完整字符边界；落在低代理项上且后方仍有码元时前进 1。
    static func alignForward(_ offset: Int, in ns: NSString) -> Int {
        let clamped = max(0, min(offset, ns.length))
        guard clamped < ns.length else { return clamped }
        return UTF16.isTrailSurrogate(ns.character(at: clamped)) && clamped + 1 < ns.length
            ? clamped + 1
            : clamped
    }

    /// 若 `[start, end)` 末尾悬空高代理项，则回退 `end`（不低于 `minEnd`）。
    static func alignEndExcludingDanglingLead(
        _ end: Int,
        in ns: NSString,
        minEnd: Int = 0
    ) -> Int {
        let clamped = max(minEnd, min(end, ns.length))
        guard clamped > minEnd, clamped > 0, clamped <= ns.length else { return clamped }
        return UTF16.isLeadSurrogate(ns.character(at: clamped - 1)) ? clamped - 1 : clamped
    }

    /// 按 `[start, end)` UTF-16 区间提取子串，自动钳制越界索引。
    static func safeSubstring(in ns: NSString, start: Int, end: Int) -> String {
        let safeStart = max(0, min(start, ns.length))
        let safeEnd = max(safeStart, min(end, ns.length))
        return ns.substring(with: NSRange(location: safeStart, length: safeEnd - safeStart))
    }

    /// 按 `(location, length)` UTF-16 区间提取子串，自动钳制越界索引。
    static func safeSubstring(in ns: NSString, location: Int, length: Int) -> String {
        safeSubstring(in: ns, start: location, end: location + max(0, length))
    }
}
