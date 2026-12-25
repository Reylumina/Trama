import Foundation
import NaturalLanguage

extension ManuscriptIndex {

    // MARK: - 中文分词、领域专名保护与查询词归一化

    /// 中文高频单字与常见小说双字停用词，降低虚词对 BM25F 长度归一化与打分的污染。
    static let stopTokens: Set<String> = [
        // 单字虚词与高频泛动词
        "的", "了", "在", "是", "我", "你", "他", "她", "它", "们", "这", "那", "有", "和", "与", "就",
        "都", "也", "很", "吗", "呢", "吧", "啊", "呀", "哦", "嗯", "着", "过", "把", "被", "从", "到",
        "对", "为", "不", "没", "说", "道", "看", "去", "来", "要", "会", "能", "可", "以", "个", "一",
        // 常见双字虚词与小说高频泛连接词
        "一个", "没有", "自己", "他们", "她们", "我们", "你们", "什么", "已经", "突然", "时候", "知道",
        "怎么", "说道", "微微", "不禁", "顿时", "这样", "那样", "还是", "只是", "可是", "但是", "因为",
        "所以", "如果", "虽然", "然后", "现在", "觉得", "看着", "听到", "一下", "一点", "一些", "这里",
        "那里", "这个", "那个", "起来", "下去", "出来", "进来", "回去", "过去", "过来", "似乎", "仿佛",
    ]

    /// 将领域专名词典预处理为小写且按长度降序的稳定列表，避免在每个句窗内重复排序。
    static func sortedDomainTerms(_ domainTerms: Set<String>) -> [String] {
        guard !domainTerms.isEmpty else { return [] }
        return Array(
            Set(
                domainTerms
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { $0.count >= 2 }
            )
        ).sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    /// 统计文本中命中的领域专名（按最长匹配不重叠计真实频次），防止「青云宗」与「青云」子串重叠虚计。
    static func extractDomainTermMatches(in text: String, domainTerms: Set<String>) -> [String] {
        extractDomainTermMatches(in: text, sortedTerms: sortedDomainTerms(domainTerms))
    }

    static func extractDomainTermMatches(in text: String, sortedTerms: [String]) -> [String] {
        guard !text.isEmpty, !sortedTerms.isEmpty else { return [] }
        let lowerText = text.lowercased()
        var occupied: [Range<String.Index>] = []
        var matches: [String] = []

        for term in sortedTerms {
            var searchStart = lowerText.startIndex
            while searchStart < lowerText.endIndex,
                  let range = lowerText.range(of: term, range: searchStart..<lowerText.endIndex) {
                let overlaps = occupied.contains { $0.lowerBound < range.upperBound && range.lowerBound < $0.upperBound }
                if !overlaps {
                    occupied.append(range)
                    matches.append(term)
                }
                searchStart = range.upperBound
            }
        }
        return matches
    }

    /// 中文友好分词（`NLTokenizer(.word)` + 简体语言锁定 + 领域专名真实频次 + 碎片单字 Bigram + 中数混排保留）：
    /// 构造双字段 BM25F 文档时，`body` 字段传 `includeDomainMatches: false` 以避免与 `entities` 字段双重计分。
    static func tokenize(
        _ text: String,
        domainTerms: Set<String> = [],
        includeDomainMatches: Bool = true
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        var tokens = includeDomainMatches
            ? extractDomainTermMatches(in: text, domainTerms: domainTerms)
            : []

        let tokenizer = NLTokenizer(unit: .word)
        if containsCJK(text) {
            tokenizer.setLanguage(.simplifiedChinese)
        }
        tokenizer.string = text

        // 记录被系统分词切碎的连续单字（要求相邻无间隔），仅在此处补滑动 Bigram 防止 OOV 漏召回。
        var singleCJKRun: [Character] = []
        var lastSingleEnd: String.Index?

        func flushSingleCJKRun() {
            defer {
                singleCJKRun.removeAll(keepingCapacity: true)
                lastSingleEnd = nil
            }
            guard singleCJKRun.count >= 2 else { return }
            for i in 0..<(singleCJKRun.count - 1) {
                let pair = String([singleCJKRun[i], singleCJKRun[i + 1]])
                if !stopTokens.contains(pair) {
                    tokens.append(pair)
                }
            }
        }

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let raw = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return true }
            let lower = raw.lowercased()
            let chars = Array(lower)
            let cjkChars = chars.filter(isCJK)
            let asciiChars = chars.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }

            if !cjkChars.isEmpty && !asciiChars.isEmpty {
                // 中英/中数混排（如“第3章”“A区”“S级”）：同时保留完整混排词、CJK 与 ASCII 片段。
                flushSingleCJKRun()
                let compact = String(chars.filter { isCJK($0) || ($0.isASCII && ($0.isLetter || $0.isNumber)) })
                if compact.count >= 2 {
                    tokens.append(compact)
                }
                let asciiWord = String(asciiChars)
                if asciiWord.count >= 2 || asciiChars.contains(where: \.isNumber) {
                    tokens.append(asciiWord)
                }
                if cjkChars.count >= 2 {
                    let word = String(cjkChars)
                    if !stopTokens.contains(word) {
                        tokens.append(word)
                    }
                } else if let ch = cjkChars.first {
                    let single = String(ch)
                    if !stopTokens.contains(single) {
                        tokens.append(single)
                    }
                }
                return true
            }

            if !cjkChars.isEmpty {
                if cjkChars.count >= 2 {
                    flushSingleCJKRun()
                    let word = String(cjkChars)
                    if !stopTokens.contains(word) {
                        tokens.append(word)
                    }
                } else {
                    let ch = cjkChars[0]
                    let single = String(ch)
                    if let prevEnd = lastSingleEnd, prevEnd == range.lowerBound {
                        singleCJKRun.append(ch)
                    } else {
                        flushSingleCJKRun()
                        singleCJKRun = [ch]
                    }
                    lastSingleEnd = range.upperBound
                    if !stopTokens.contains(single) {
                        tokens.append(single)
                    }
                }
            } else if !asciiChars.isEmpty {
                flushSingleCJKRun()
                let asciiWord = String(asciiChars)
                if asciiWord.count >= 2 || asciiChars.contains(where: \.isNumber) {
                    tokens.append(asciiWord)
                }
            } else {
                flushSingleCJKRun()
            }
            return true
        }
        flushSingleCJKRun()

        return tokens.isEmpty ? fallbackBigramTokens(text) : tokens
    }

    static func fallbackBigramTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var asciiWord = ""
        var cjkRun: [Character] = []

        func flushASCII() {
            if asciiWord.count >= 2 || asciiWord.contains(where: \.isNumber) {
                tokens.append(asciiWord.lowercased())
            }
            asciiWord = ""
        }

        func flushCJK() {
            guard !cjkRun.isEmpty else { return }
            if cjkRun.count == 1 {
                let single = String(cjkRun[0])
                if !stopTokens.contains(single) {
                    tokens.append(single)
                }
            } else {
                for i in 0..<(cjkRun.count - 1) {
                    let pair = String([cjkRun[i], cjkRun[i + 1]])
                    if !stopTokens.contains(pair) {
                        tokens.append(pair)
                    }
                }
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        for ch in text {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                flushCJK()
                asciiWord.append(ch)
            } else if isCJK(ch) {
                flushASCII()
                cjkRun.append(ch)
            } else {
                flushASCII()
                flushCJK()
            }
        }
        flushASCII()
        flushCJK()
        return tokens
    }

    static func containsCJK(_ text: String) -> Bool {
        text.contains(where: isCJK)
    }

    static func isCJK(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
    }
}
