import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// 共享中文分词内核：统一 CJK 判定、基础停用词、单字碎片 Bigram 与跨平台回退切分。
public enum CJKTokenizerCore {

    /// 高频单字虚词与常见小说双字泛连接词，供 Trama 与 Muse 检索共用。
    public static let baseStopTokens: Set<String> = [
        "的", "了", "在", "是", "我", "你", "他", "她", "它", "们", "这", "那", "有", "和", "与", "就",
        "都", "也", "很", "吗", "呢", "吧", "啊", "呀", "哦", "嗯", "着", "过", "把", "被", "从", "到",
        "对", "为", "不", "没", "说", "道", "看", "去", "来", "要", "会", "能", "可", "以", "个", "一",
        "一个", "没有", "自己", "他们", "她们", "我们", "你们", "什么", "已经", "突然", "时候", "知道",
        "怎么", "说道", "微微", "不禁", "顿时", "这样", "那样", "还是", "只是", "可是", "但是", "因为",
        "所以", "如果", "虽然", "然后", "现在", "觉得", "看着", "听到", "一下", "一点", "一些", "这里",
        "那里", "这个", "那个", "起来", "下去", "出来", "进来", "回去", "过去", "过来", "似乎", "仿佛",
    ]

    /// 批量分词：在 Apple 平台复用单个 `NLTokenizer(.word)` 实例，避免逐段构造开销。
    public static func tokenizeBatch(
        _ texts: [String],
        stopTokens: Set<String> = baseStopTokens
    ) -> [[String]] {
        #if canImport(NaturalLanguage)
        let cjkTokenizer = NLTokenizer(unit: .word)
        cjkTokenizer.setLanguage(.simplifiedChinese)
        let defaultTokenizer = NLTokenizer(unit: .word)
        return texts.map { text in
            guard !text.isEmpty else { return [] }
            let tokenizer = containsCJK(text) ? cjkTokenizer : defaultTokenizer
            return tokenize(text, using: tokenizer, stopTokens: stopTokens, leadingTokens: [])
        }
        #else
        return texts.map { text in
            text.isEmpty ? [] : fallbackBigramTokens(text, stopTokens: stopTokens)
        }
        #endif
    }

    /// 中文友好分词：Apple 平台优先 `NLTokenizer(.word)` 简体锁定 + 相邻碎片单字 Bigram，
    /// 非 Apple 平台退回确定性 Bigram + ASCII 词切分。
    public static func tokenize(
        _ text: String,
        stopTokens: Set<String> = baseStopTokens,
        leadingTokens: [String] = []
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        #if canImport(NaturalLanguage)
        let tokenizer = NLTokenizer(unit: .word)
        if containsCJK(text) {
            tokenizer.setLanguage(.simplifiedChinese)
        }
        return tokenize(text, using: tokenizer, stopTokens: stopTokens, leadingTokens: leadingTokens)
        #else
        return leadingTokens + fallbackBigramTokens(text, stopTokens: stopTokens)
        #endif
    }

    #if canImport(NaturalLanguage)
    private static func tokenize(
        _ text: String,
        using tokenizer: NLTokenizer,
        stopTokens: Set<String>,
        leadingTokens: [String]
    ) -> [String] {
        var tokens = leadingTokens
        tokenizer.string = text

        var singleCJKRun: [Character] = []
        var lastSingleEnd: String.Index?
        var pendingSingleASCII: (token: String, endIndex: String.Index)?

        func flushSingleCJKRun() {
            appendBigrams(from: singleCJKRun, stopTokens: stopTokens, into: &tokens)
            singleCJKRun.removeAll(keepingCapacity: true)
            lastSingleEnd = nil
        }

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let raw = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return true }
            let chars = Array(raw.lowercased())
            let cjkChars = chars.filter(isCJK)
            let asciiChars = chars.filter(isASCIIWordChar)

            if !cjkChars.isEmpty && !asciiChars.isEmpty {
                flushSingleCJKRun()
                pendingSingleASCII = nil
                appendMixedToken(chars: chars, cjkChars: cjkChars, asciiChars: asciiChars, stopTokens: stopTokens, into: &tokens)
            } else if !cjkChars.isEmpty {
                if let pending = pendingSingleASCII, pending.endIndex == range.lowerBound {
                    tokens.append(pending.token + String(cjkChars))
                }
                pendingSingleASCII = nil
                if cjkChars.count >= 2 {
                    flushSingleCJKRun()
                    appendIfAllowed(String(cjkChars), stopTokens: stopTokens, into: &tokens)
                } else {
                    let ch = cjkChars[0]
                    if lastSingleEnd == range.lowerBound {
                        singleCJKRun.append(ch)
                    } else {
                        flushSingleCJKRun()
                        singleCJKRun = [ch]
                    }
                    lastSingleEnd = range.upperBound
                    appendIfAllowed(String(ch), stopTokens: stopTokens, into: &tokens)
                }
            } else if !asciiChars.isEmpty {
                flushSingleCJKRun()
                if asciiChars.count == 1, !asciiChars[0].isNumber {
                    pendingSingleASCII = (String(asciiChars), range.upperBound)
                } else {
                    pendingSingleASCII = nil
                }
                appendASCIIIfSignificant(asciiChars, into: &tokens)
            } else {
                flushSingleCJKRun()
                pendingSingleASCII = nil
            }
            return true
        }
        flushSingleCJKRun()

        return tokens.isEmpty ? fallbackBigramTokens(text, stopTokens: stopTokens) : tokens
    }
    #endif

    public static func fallbackBigramTokens(
        _ text: String,
        stopTokens: Set<String> = baseStopTokens
    ) -> [String] {
        var tokens: [String] = []
        var asciiChars: [Character] = []
        var cjkRun: [Character] = []

        func flushASCII() {
            appendASCIIIfSignificant(asciiChars, lowercased: true, into: &tokens)
            asciiChars.removeAll(keepingCapacity: true)
        }

        func flushCJK() {
            if cjkRun.count == 1 {
                appendIfAllowed(String(cjkRun[0]), stopTokens: stopTokens, into: &tokens)
            } else {
                appendBigrams(from: cjkRun, stopTokens: stopTokens, into: &tokens)
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        for ch in text {
            if isASCIIWordChar(ch) {
                flushCJK()
                asciiChars.append(ch)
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

    public static func containsCJK(_ text: String) -> Bool {
        text.contains(where: isCJK)
    }

    public static func isCJK(_ ch: Character) -> Bool {
        guard let value = ch.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value)
    }

    // MARK: - 内部切分辅助

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    private static func appendIfAllowed(
        _ token: String,
        stopTokens: Set<String>,
        into tokens: inout [String]
    ) {
        if !stopTokens.contains(token) {
            tokens.append(token)
        }
    }

    private static func appendASCIIIfSignificant(
        _ chars: [Character],
        lowercased: Bool = false,
        into tokens: inout [String]
    ) {
        guard !chars.isEmpty else { return }
        if chars.count >= 2 || chars.contains(where: \.isNumber) {
            let word = String(chars)
            tokens.append(lowercased ? word.lowercased() : word)
        }
    }

    private static func appendBigrams(
        from run: [Character],
        stopTokens: Set<String>,
        into tokens: inout [String]
    ) {
        guard run.count >= 2 else { return }
        for index in 0..<(run.count - 1) {
            let pair = String([run[index], run[index + 1]])
            appendIfAllowed(pair, stopTokens: stopTokens, into: &tokens)
        }
    }

    private static func appendMixedToken(
        chars: [Character],
        cjkChars: [Character],
        asciiChars: [Character],
        stopTokens: Set<String>,
        into tokens: inout [String]
    ) {
        let compact = String(chars.filter { isCJK($0) || isASCIIWordChar($0) })
        if compact.count >= 2 {
            tokens.append(compact)
        }
        appendASCIIIfSignificant(asciiChars, into: &tokens)
        appendIfAllowed(String(cjkChars), stopTokens: stopTokens, into: &tokens)
    }
}
