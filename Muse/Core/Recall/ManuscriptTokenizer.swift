import Foundation
import NaturalLanguage

/// 中文长文分词与查询归一化，供段落级 BM25F 与工具检索共用。
enum ManuscriptTokenizer {

    /// 高频虚词、小说泛连接词及常见写作元指令词；元指令词不承载正文检索信号。
    static let stopTokens: Set<String> = [
        "的", "了", "在", "是", "我", "你", "他", "她", "它", "们", "这", "那", "有", "和", "与", "就",
        "都", "也", "很", "吗", "呢", "吧", "啊", "呀", "哦", "嗯", "着", "过", "把", "被", "从", "到",
        "对", "为", "不", "没", "说", "道", "看", "去", "来", "要", "会", "能", "可", "以", "个", "一",
        "请", "帮我", "请帮我", "回顾", "前文", "前面", "之前", "参照", "参考", "根据", "总结", "描写",
        "续写", "这段", "刚才", "原文", "片段", "提到", "提及", "看看", "查一下", "上下文", "衔接",
        "接着", "继续写", "相关", "细节", "内容",
        "一个", "没有", "自己", "他们", "她们", "我们", "你们", "什么", "已经", "突然", "时候", "知道",
        "怎么", "说道", "微微", "不禁", "顿时", "这样", "那样", "还是", "只是", "可是", "但是", "因为",
        "所以", "如果", "虽然", "然后", "现在", "觉得", "看着", "听到", "一下", "一点", "一些", "这里",
        "那里", "这个", "那个", "起来", "下去", "出来", "进来", "回去", "过去", "过来", "似乎", "仿佛",
    ]

    private static let separators = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)

    /// 查询中的字面短语（按标点与空白切分），用于 BM25F 精确命中加分。
    static func literalPhrases(in query: String) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var phrases: [String] = []
        var seen: Set<String> = []
        for segment in trimmed.components(separatedBy: separators) {
            let clean = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            let key = clean.lowercased()
            guard !stopTokens.contains(key), seen.insert(key).inserted else { continue }
            phrases.append(clean)
        }
        return phrases.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }
    }

    static func weightedQueryTerms(for query: String) -> [BM25FEngine.QueryTerm] {
        var terms: [BM25FEngine.QueryTerm] = []
        for token in tokenize(query) where !stopTokens.contains(token.lowercased()) {
            terms.append(BM25FEngine.QueryTerm(token: token, weight: 1.0))
        }
        for phrase in literalPhrases(in: query) {
            terms.append(BM25FEngine.QueryTerm(token: phrase, weight: 1.35))
        }
        return BM25FEngine.deduplicateQueryTerms(terms)
    }

    /// 中文友好分词：简体分词 + 单字碎片 Bigram + 中英/中数混排保留。
    static func tokenize(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var tokens: [String] = []

        let tokenizer = NLTokenizer(unit: .word)
        if containsCJK(text) {
            tokenizer.setLanguage(.simplifiedChinese)
        }
        tokenizer.string = text

        var singleCJKRun: [Character] = []
        var lastSingleEnd: String.Index?

        func flushSingleCJKRun() {
            defer {
                singleCJKRun.removeAll(keepingCapacity: true)
                lastSingleEnd = nil
            }
            guard singleCJKRun.count >= 2 else { return }
            for index in 0..<(singleCJKRun.count - 1) {
                let pair = String([singleCJKRun[index], singleCJKRun[index + 1]])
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
                flushSingleCJKRun()
                let compact = String(chars.filter {
                    isCJK($0) || ($0.isASCII && ($0.isLetter || $0.isNumber))
                })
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
                for index in 0..<(cjkRun.count - 1) {
                    let pair = String([cjkRun[index], cjkRun[index + 1]])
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
        let value = scalar.value
        return (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value)
    }
}
